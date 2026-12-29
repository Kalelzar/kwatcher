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

// Column and table shape is expressed with marker structs (PK/FK/Table).
// A struct is one of ours only if it declares a `kind: Kind` decl, so a
// user struct that happens to name a field `kind` is never misread.

pub const Kind = enum {
    table,
    foreign_key,
    primary_key,
    wrapper,
};

/// The marker kind of `T`, or null when `T` is not one of our marker types.
/// The decl's type is checked against `Kind` so a user struct that happens
/// to declare its own `kind` is not misread as a marker.
pub fn markerKind(comptime T: type) ?Kind {
    if (@typeInfo(T) != .@"struct") return null;
    if (!@hasDecl(T, "kind")) return null;
    if (@TypeOf(T.kind) != Kind) return null;
    return T.kind;
}

pub fn isMarker(comptime T: type, comptime k: Kind) bool {
    return (markerKind(T) orelse return false) == k;
}

pub fn assertTable(comptime T: type) void {
    if (comptime !isMarker(T, .table)) {
        @compileError("Expected a table, got " ++ @typeName(T));
    }
}

/// Column properties markers accumulate as they compose. Markers flatten:
/// wrapping another marker grabs its underlying `value` type (no nesting)
/// and copies its properties forward, so `PK(Unique(u64))` and
/// `Unique(PK(u64))` are the same shape.
/// The referential actions of a REFERENCES constraint.
pub const FkAction = enum { no_action, restrict, set_null, set_default, cascade };
pub const Prop = union(enum) {
    unique,
    on_delete: FkAction,
    on_update: FkAction,
};

/// The property list `T` forwards; empty for unmarked types.
pub fn forwardedProps(comptime T: type) []const Prop {
    if (@typeInfo(T) != .@"struct") return &.{};
    if (!@hasDecl(T, "properties")) return &.{};
    return T.properties;
}

pub fn hasProperty(comptime T: type, comptime p: Prop) bool {
    inline for (comptime forwardedProps(T)) |q| {
        if (std.meta.activeTag(q) == std.meta.activeTag(p)) return true;
    }
    return false;
}

pub const FkActionSlot = enum { on_delete, on_update };

/// The referential action `T`'s marker chain carries for `slot`, if any.
/// Conflicting duplicates are a bug in the schema, not a preference.
pub fn fkActionOf(comptime T: type, comptime slot: FkActionSlot) ?FkAction {
    comptime var found: ?FkAction = null;
    inline for (comptime forwardedProps(T)) |p| {
        const action: ?FkAction = switch (p) {
            .unique => null,
            .on_delete => |a| if (slot == .on_delete) a else null,
            .on_update => |a| if (slot == .on_update) a else null,
        };
        if (action) |a| {
            if (found != null) {
                @compileError("Conflicting " ++ @tagName(slot) ++ " actions in one marker chain.");
            }
            found = a;
        }
    }
    return found;
}

/// Rejects wrapping a marker whose kind already decides the column role:
/// key markers may only wrap property wrappers (Unique), not each other.
fn assertWrappable(comptime marker: []const u8, comptime T: type) void {
    if (markerKind(T)) |k| {
        if (k != .wrapper) {
            @compileError(marker ++ " may only wrap property markers (e.g. Unique), not a ." ++ @tagName(k) ++ " marker.");
        }
    }
}

pub fn PK(comptime T: type) type {
    const V = stripMarker(T);
    assertWrappable("PK", T);
    return struct {
        pub const kind: Kind = .primary_key;
        pub const properties = forwardedProps(T);
        value: V,
    };
}

pub fn FK(comptime Ref: type, comptime T: type) type {
    const V = stripMarker(T);
    assertWrappable("FK", T);
    // Target validation (is-a-table, PK type match) is deferred to fkIr at
    // schema-gen time: touching Ref's fields here would force eager resolution
    // and reintroduce the dependency cycle on mutual references.
    return struct {
        pub const kind: Kind = .foreign_key;
        pub const Target = Ref;
        pub const properties = forwardedProps(T);
        value: V,
    };
}

/// Shared flattening body for property wrappers: strip the operand to its
/// underlying value type, keep its kind (or become a plain `.wrapper`),
/// forward the FK target when present, and prepend `extra` to the
/// forwarded properties.
fn Wrapped(comptime T: type, comptime extra: []const Prop) type {
    const V = stripMarker(T);
    const props = extra ++ forwardedProps(T);

    if (comptime isMarker(T, .table)) {
        @compileError("Property wrappers wrap columns, not tables.");
    }
    if (comptime isMarker(T, .foreign_key)) {
        // Forward the FK's target so fkIr keeps working on the flattened
        // marker.
        return struct {
            pub const kind: Kind = .foreign_key;
            pub const Target = T.Target;
            pub const properties: []const Prop = props;
            value: V,
        };
    }
    return struct {
        pub const kind: Kind = if (markerKind(T)) |m| m else .wrapper;
        pub const properties: []const Prop = props;
        value: V,
    };
}

pub fn Unique(comptime T: type) type {
    return Wrapped(T, &.{.unique});
}

/// Referential actions only exist on REFERENCES constraints, so these
/// require the wrapped chain to already be a foreign key — which also
/// makes a misplaced action unrepresentable (PK/FK only admit `.wrapper`
/// operands, so an action can never sneak in from the inside).
fn assertFkChain(comptime what: []const u8, comptime T: type) void {
    if (comptime !isMarker(T, .foreign_key)) {
        @compileError(what ++ " requires a foreign-key column (referential actions only exist on REFERENCES constraints); got " ++ @typeName(T));
    }
}

pub fn OnDelete(comptime action: FkAction, comptime T: type) type {
    assertFkChain("OnDelete", T);
    return Wrapped(T, &.{.{ .on_delete = action }});
}

pub fn OnUpdate(comptime action: FkAction, comptime T: type) type {
    assertFkChain("OnUpdate", T);
    return Wrapped(T, &.{.{ .on_update = action }});
}

/// ON DELETE CASCADE — the colloquial "cascade". ON UPDATE stays at
/// the database's default; use OnUpdate explicitly for update propagation.
pub fn Cascade(comptime T: type) type {
    return OnDelete(.cascade, T);
}

pub fn Table(comptime table_name: @EnumLiteral(), comptime T: type) type {
    return struct {
        pub const kind: Kind = .table;
        pub const name = table_name;
        pub const external = false;
        data: T,
    };
}

/// A table that another application owns and migrates. `T` names the columns
/// this one reads or writes, which needn't be all of them. It never takes part
/// in migrations; the driver checks at startup that the columns are there.
pub fn External(comptime table_name: @EnumLiteral(), comptime T: type) type {
    return struct {
        pub const kind: Kind = .table;
        pub const name = table_name;
        pub const external = true;
        data: T,
    };
}

pub fn PrimaryOf(comptime T: type) []const u8 {
    assertTable(T);
    inline for (metac.fields(@FieldType(T, "data"))) |f| {
        if (comptime isMarker(f.type, .primary_key)) return f.name;
    }
    @compileError("Table '" ++ @tagName(T.name) ++ "' has no primary key.");
}

/// Table-level constraint groups declared as `pub const constraints` on the
/// payload struct:
///
///     pub const constraints = .{
///         .unique = .{ .{ .wanted_id, .registration_id } },
///     };
///
/// Returns the UNIQUE groups as column-name lists; empty when the decl is
/// absent. The decl must be `pub` — a private decl is invisible to @hasDecl
/// from here and gets silently ignored. Shape is validated here; column
/// existence is checked in TableIrOf, where the real column list exists
/// (relation-only fields emit no column).
pub fn uniqueGroupsOf(comptime Tbl: type) []const []const []const u8 {
    assertTable(Tbl);
    const Data = @FieldType(Tbl, "data");
    if (!@hasDecl(Data, "constraints")) return &.{};
    const tbl = "Table '" ++ @tagName(Tbl.name) ++ "'";
    const cons = Data.constraints;
    const C = @TypeOf(cons);
    if (@typeInfo(C) != .@"struct" or @typeInfo(C).@"struct".is_tuple) {
        @compileError(tbl ++ ": constraints must be a struct literal like .{ .unique = .{ .{ .a, .b } } }");
    }
    inline for (metac.fields(C)) |f| {
        if (!std.mem.eql(u8, f.name, "unique")) {
            @compileError(tbl ++ ": unknown constraint '" ++ f.name ++ "' (supported: unique).");
        }
    }
    if (!@hasField(C, "unique")) return &.{};
    const list = cons.unique;
    const L = @TypeOf(list);
    if (@typeInfo(L) != .@"struct" or !@typeInfo(L).@"struct".is_tuple or metac.fields(L).len == 0) {
        @compileError(tbl ++ ": constraints.unique must be a non-empty tuple of column groups, e.g. .{ .{ .a, .b } }");
    }
    comptime var groups: []const []const []const u8 = &.{};
    inline for (list) |group| {
        const G = @TypeOf(group);
        if (@typeInfo(G) != .@"struct" or !@typeInfo(G).@"struct".is_tuple) {
            @compileError(tbl ++ ": each unique group must be a tuple of column names, e.g. .{ .a, .b }");
        }
        comptime var names: []const []const u8 = &.{};
        inline for (group) |el| {
            if (@TypeOf(el) != @EnumLiteral()) {
                @compileError(tbl ++ ": unique group entries must be column enum literals (e.g. .wanted_id).");
            }
            for (names) |n| {
                if (std.mem.eql(u8, n, @tagName(el))) {
                    @compileError(tbl ++ ": duplicate column '" ++ @tagName(el) ++ "' in a unique group.");
                }
            }
            names = names ++ &[_][]const u8{@tagName(el)};
        }
        if (names.len < 2) {
            @compileError(tbl ++ ": a unique group needs at least two columns; use Unique for single-column uniqueness.");
        }
        for (groups) |g| {
            if (g.len == names.len) {
                comptime var same = true;
                for (g, names) |a, b| {
                    if (!std.mem.eql(u8, a, b)) same = false;
                }
                if (same) @compileError(tbl ++ ": duplicate unique group.");
            }
        }
        groups = groups ++ &[_][]const []const u8{names};
    }
    return groups;
}

pub const IndexColumn = struct {
    name: []const u8,
    desc: bool = false,
};

pub const Index = struct {
    name: []const u8,
    columns: []const IndexColumn,
    unique: bool = false,
};

/// Indexes declared as `pub const indexes` on the payload struct, one field
/// for each, named as the index is in the database:
///
///     pub const indexes = .{
///         .visit_latest = .{ .on = .{ .user_id, .{ .desc = .at } } },
///         .visit_token = .{ .on = .{.token}, .unique = true },
///     };
///
/// The decl must be `pub`, like `constraints`. That the columns exist is
/// checked in TableIrOf.
pub fn indexesOf(comptime Tbl: type) []const Index {
    assertTable(Tbl);
    const Data = @FieldType(Tbl, "data");
    if (!@hasDecl(Data, "indexes")) return &.{};
    const tbl = "Table '" ++ @tagName(Tbl.name) ++ "'";
    const decl = Data.indexes;
    comptime var res: []const Index = &.{};
    inline for (metac.fields(@TypeOf(decl))) |f| {
        const spec = @field(decl, f.name);
        inline for (metac.fields(@TypeOf(spec))) |sf| {
            if (!std.mem.eql(u8, sf.name, "on") and !std.mem.eql(u8, sf.name, "unique")) {
                @compileError(tbl ++ ": index '" ++ f.name ++ "' has an unknown field '" ++ sf.name ++ "' (supported: on, unique).");
            }
        }
        if (!@hasField(@TypeOf(spec), "on") or metac.fields(@TypeOf(spec.on)).len == 0) {
            @compileError(tbl ++ ": index '" ++ f.name ++ "' needs its columns, e.g. .{ .on = .{ .a, .{ .desc = .b } } }");
        }
        comptime var cols: []const IndexColumn = &.{};
        inline for (spec.on) |el| {
            const col: IndexColumn = if (@TypeOf(el) == @EnumLiteral())
                .{ .name = @tagName(el) }
            else if (@hasField(@TypeOf(el), "desc"))
                .{ .name = @tagName(el.desc), .desc = true }
            else
                @compileError(tbl ++ ": index '" ++ f.name ++ "': a column is .name or .{ .desc = .name }.");
            cols = cols ++ &[_]IndexColumn{col};
        }
        res = res ++ &[_]Index{.{
            .name = f.name,
            .columns = cols,
            .unique = if (@hasField(@TypeOf(spec), "unique")) spec.unique else false,
        }};
    }
    return res;
}

// ==== Shape helpers ================================================
// Marker-aware type surgery shared by the IR reflection and the query
// builder.

/// Strips optional and (non-u8) slice wrappers off a field type.
pub fn Unwrap(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| Unwrap(o.child),
        .pointer => |p| if (p.size == .slice and p.child != u8) Unwrap(p.child) else T,
        else => T,
    };
}

/// True when `T` is a single FK column (possibly optional), as opposed to a
/// slice of FKs.
pub fn isSingularFk(comptime T: type) bool {
    const Bare = if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
    return isMarker(Bare, .foreign_key);
}

/// The Zig value type behind a marker (PK/FK), or `T` itself when unmarked.
pub fn stripMarker(comptime T: type) type {
    if (markerKind(T) != null) return @FieldType(T, "value");
    return T;
}

/// The field type of `Target`'s FK back to `Owner`, or null when `Target` has
/// no such column. Only safe at schema-gen time (resolves Target's fields).
pub fn FKFor(comptime Target: type, comptime Owner: type) ?type {
    assertTable(Target);
    inline for (metac.fields(@FieldType(Target, "data"))) |f| {
        const Bare = Unwrap(f.type);
        if (comptime (isMarker(Bare, .foreign_key) and Bare.Target == Owner)) {
            return f.type;
        }
    }
    return null;
}

/// All of `Target`'s singular FK column names pointing at `Owner`.
/// Unlike FKFor this ignores slice FKs: only singular FKs can carry a join.
pub fn fkFieldNames(comptime Target: type, comptime Owner: type) []const []const u8 {
    comptime var res: []const []const u8 = &.{};
    inline for (metac.fields(@FieldType(Target, "data"))) |f| {
        if (comptime isSingularFk(f.type)) {
            const Bare = if (@typeInfo(f.type) == .optional) @typeInfo(f.type).optional.child else f.type;
            if (comptime Bare.Target == Owner) res = res ++ &[_][]const u8{f.name};
        }
    }
    return res;
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
