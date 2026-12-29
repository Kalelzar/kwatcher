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
const model = @import("model.zig");
const Ir = @import("ir.zig").Ir;

/// The query builder for the backend `B`.
pub fn QueryOf(comptime B: type) type {
    return struct {
        const ir = Ir(B);
        const dbm = B;
        const Db = B.Db;
        const Stmt = B.Stmt;

        // Typestate chain: Query.from -> FromQuery(join, select) ->
        // SelectedQuery(where, orderby) -> WhereQuery(orderby) -> OrderedQuery.
        // Illegal orders (where after orderby, select twice) simply don't have
        // the method. SQL text is comptime; bound values travel as fields.

        pub const Op = enum { equals, not_equals, lt, lte, gt, gte, like };
        pub const Dir = enum { asc, desc };

        fn opSql(comptime op: Op) []const u8 {
            return switch (op) {
                .equals => "=",
                .not_equals => "<>",
                .lt => "<",
                .lte => "<=",
                .gt => ">",
                .gte => ">=",
                .like => "LIKE",
            };
        }

        const QTable = struct { alias: []const u8, T: type };
        const QSelect = struct { table: []const u8, column: []const u8, out: [:0]const u8 };
        const QState = struct {
            tables: []const QTable,
            from_join: []const u8,
            selects: []const QSelect = &.{},
        };

        fn tableByAlias(comptime s: QState, comptime alias: []const u8) type {
            for (s.tables) |t| {
                if (std.mem.eql(u8, t.alias, alias)) return t.T;
            }
            @compileError("Unknown table alias '" ++ alias ++ "'");
        }

        /// The Zig type a select on this column yields (markers stripped).
        fn columnZigType(comptime T: type, comptime col: []const u8) type {
            const F = @FieldType(@FieldType(T, "data"), col);
            const ti = @typeInfo(F);
            if (ti == .optional) return ?model.stripMarker(ti.optional.child);
            if (ti == .pointer and ti.pointer.size == .slice and ti.pointer.child != u8) {
                @compileError("'" ++ col ++ "' is a relation, not a column.");
            }
            return model.stripMarker(F);
        }

        const Resolved = struct { sql: []const u8, T: type };

        /// Maps an output alias from select() back to its qualified column.
        fn resolveOut(comptime s: QState, comptime out: []const u8) Resolved {
            for (s.selects) |sel| {
                if (std.mem.eql(u8, sel.out, out)) {
                    return .{
                        .sql = B.ident(sel.table) ++ "." ++ B.ident(sel.column),
                        .T = columnZigType(tableByAlias(s, sel.table), sel.column),
                    };
                }
            }
            @compileError("Unknown output alias '" ++ out ++ "'. Aliases come from select().");
        }

        fn OutType(comptime s: QState, comptime col: @EnumLiteral()) type {
            return resolveOut(s, @tagName(col)).T;
        }

        fn whereFrag(comptime s: QState, comptime col: @EnumLiteral(), comptime op: Op) []const u8 {
            return resolveOut(s, @tagName(col)).sql ++ " " ++ opSql(op) ++ " ?";
        }

        fn orderFrag(comptime s: QState, comptime col: @EnumLiteral(), comptime dir: Dir) []const u8 {
            return resolveOut(s, @tagName(col)).sql ++ switch (dir) {
                .asc => " ASC",
                .desc => " DESC",
            };
        }

        fn buildSql(comptime s: QState, comptime where_frag: ?[]const u8, comptime order_frag: ?[]const u8) []const u8 {
            comptime var sql: []const u8 = "SELECT ";
            for (s.selects, 0..) |sel, i| {
                if (i != 0) sql = sql ++ ",";
                sql = sql ++ B.ident(sel.table) ++ "." ++ B.ident(sel.column) ++ " AS " ++ B.ident(sel.out);
            }
            sql = sql ++ " FROM " ++ s.from_join;
            if (where_frag) |w| sql = sql ++ " WHERE " ++ w;
            if (order_frag) |o| sql = sql ++ " ORDER BY " ++ o;
            return sql;
        }

        /// The result-row struct for a projection: field names are the output
        /// aliases, field types come from the underlying columns.
        pub fn RowType(comptime s: QState) type {
            comptime var names: [s.selects.len][:0]const u8 = undefined;
            comptime var types: [s.selects.len]type = undefined;
            for (s.selects, 0..) |sel, i| {
                names[i] = sel.out;
                types[i] = columnZigType(tableByAlias(s, sel.table), sel.column);
            }
            const field_names = names;
            const field_types = types;
            const attrs: [s.selects.len]std.lang.Type.Struct.FieldAttributes = @splat(.{});
            return @Struct(.auto, null, &field_names, &field_types, &attrs);
        }

        fn fromState(comptime alias: @EnumLiteral(), comptime T: type) QState {
            model.assertTable(T);
            const a = @tagName(alias);
            return .{
                .tables = &.{.{ .alias = a, .T = T }},
                .from_join = B.ident(@tagName(T.name)) ++ " " ++ B.ident(a),
            };
        }

        fn joinCond(comptime lt: []const u8, comptime lc: []const u8, comptime rt: []const u8, comptime rc: []const u8) []const u8 {
            return B.ident(lt) ++ "." ++ B.ident(lc) ++ " = " ++ B.ident(rt) ++ "." ++ B.ident(rc);
        }

        fn appendJoin(comptime s: QState, comptime a: []const u8, comptime T: type, comptime on: []const u8) QState {
            for (s.tables) |t| {
                if (std.mem.eql(u8, t.alias, a)) @compileError("Duplicate table alias '" ++ a ++ "'");
            }
            return .{
                .tables = s.tables ++ &[_]QTable{.{ .alias = a, .T = T }},
                .from_join = s.from_join ++ " JOIN " ++ B.ident(@tagName(T.name)) ++ " " ++ B.ident(a) ++ " ON " ++ on,
                .selects = s.selects,
            };
        }

        fn joinState(comptime s: QState, comptime alias: @EnumLiteral(), comptime T: type) QState {
            model.assertTable(T);
            const a = @tagName(alias);
            // Infer the join condition from FK metadata, in either direction.
            // Exactly one candidate must exist; more than one means the schema
            // has several FK paths and the caller must pick with joinOn.
            comptime var candidates: []const []const u8 = &.{};
            for (s.tables) |t| {
                for (model.fkFieldNames(T, t.T)) |col| {
                    candidates = candidates ++ &[_][]const u8{joinCond(a, col, t.alias, model.PrimaryOf(t.T))};
                }
                for (model.fkFieldNames(t.T, T)) |col| {
                    candidates = candidates ++ &[_][]const u8{joinCond(t.alias, col, a, model.PrimaryOf(T))};
                }
            }
            if (candidates.len == 0) {
                @compileError("No foreign-key relation between '" ++ @tagName(T.name) ++ "' and any joined table.");
            }
            if (candidates.len > 1) {
                comptime var list: []const u8 = "";
                for (candidates, 0..) |cand, i| {
                    if (i != 0) list = list ++ ", ";
                    list = list ++ cand;
                }
                @compileError("Ambiguous join for '" ++ @tagName(T.name) ++ "' (candidates: " ++ list ++ "). Use joinOn(alias, Table, .fk_column) to pick one.");
            }
            return appendJoin(s, a, T, candidates[0]);
        }

        fn joinOnState(comptime s: QState, comptime alias: @EnumLiteral(), comptime T: type, comptime fk_col: @EnumLiteral()) QState {
            model.assertTable(T);
            const a = @tagName(alias);
            const colname = @tagName(fk_col);
            comptime var matches: []const []const u8 = &.{};
            for (s.tables) |t| {
                for (model.fkFieldNames(T, t.T)) |col| {
                    if (std.mem.eql(u8, col, colname)) {
                        matches = matches ++ &[_][]const u8{joinCond(a, col, t.alias, model.PrimaryOf(t.T))};
                    }
                }
                for (model.fkFieldNames(t.T, T)) |col| {
                    if (std.mem.eql(u8, col, colname)) {
                        matches = matches ++ &[_][]const u8{joinCond(t.alias, col, a, model.PrimaryOf(T))};
                    }
                }
            }
            if (matches.len == 0) {
                @compileError("No foreign-key column '" ++ colname ++ "' connecting '" ++ @tagName(T.name) ++ "' with the joined tables.");
            }
            if (matches.len > 1) {
                @compileError("Foreign-key column '" ++ colname ++ "' is ambiguous across the joined tables.");
            }
            return appendJoin(s, a, T, matches[0]);
        }

        fn selectState(comptime s: QState, comptime proj: anytype) QState {
            comptime var sels: []const QSelect = &.{};
            for (metac.fields(@TypeOf(proj))) |tf| {
                const T = tableByAlias(s, tf.name);
                const inner = @field(proj, tf.name);
                for (metac.fields(@TypeOf(inner))) |cf| {
                    if (!@hasField(@FieldType(T, "data"), cf.name)) {
                        @compileError("Table alias '" ++ tf.name ++ "' has no column '" ++ cf.name ++ "'");
                    }
                    const outname = @tagName(@field(inner, cf.name));
                    for (sels) |sel| {
                        if (std.mem.eql(u8, sel.out, outname)) {
                            @compileError("Duplicate output alias '" ++ outname ++ "'");
                        }
                    }
                    sels = sels ++ &[_]QSelect{.{ .table = tf.name, .column = cf.name, .out = outname }};
                }
            }
            if (sels.len == 0) @compileError("Empty selection.");
            return .{ .tables = s.tables, .from_join = s.from_join, .selects = sels };
        }

        fn FromQuery(comptime s: QState) type {
            return struct {
                const Self = @This();
                pub fn join(self: Self, comptime alias: @EnumLiteral(), comptime T: type) FromQuery(joinState(s, alias, T)) {
                    _ = self;
                    return .{};
                }
                /// Explicit FK-column pick for when join() would be ambiguous
                /// (several FKs between the two tables).
                pub fn joinOn(self: Self, comptime alias: @EnumLiteral(), comptime T: type, comptime fk_col: @EnumLiteral()) FromQuery(joinOnState(s, alias, T, fk_col)) {
                    _ = self;
                    return .{};
                }
                pub fn select(self: Self, comptime proj: anytype) SelectedQuery(selectState(s, proj)) {
                    _ = self;
                    return .{};
                }
            };
        }

        fn SelectedQuery(comptime s: QState) type {
            return struct {
                const Self = @This();
                pub const Row = RowType(s);
                stmt: ?Stmt = null,
                pub fn where(self: Self, comptime col: @EnumLiteral(), comptime op: Op, value: OutType(s, col)) WhereQuery(s, whereFrag(s, col, op), &.{OutType(s, col)}) {
                    _ = self;
                    return .{ .args = .{value} };
                }
                pub fn orderby(self: Self, comptime col: @EnumLiteral(), comptime dir: Dir) OrderedQuery(s, null, orderFrag(s, col, dir), &.{}) {
                    _ = self;
                    return .{ .args = .{} };
                }
                /// At most `n` rows.
                pub fn limit(_: Self, n: u32) LimitedQuery(s, null, null, &.{}) {
                    return .{ .args = appendArg(&.{}, .{}, i64, n) };
                }
                pub fn sql(self: Self) []const u8 {
                    _ = self;
                    return comptime B.finish(buildSql(s, null, null));
                }
                pub fn next(self: *Self, db: *Db, allocator: std.mem.Allocator) !?Row {
                    return B.execNext(Row, self.sql(), &self.stmt, .{}, db, allocator);
                }
                pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
                    _ = allocator; // row data is caller-owned; nothing duped here
                    if (self.stmt) |stmt| stmt.deinit();
                    self.stmt = null;
                }
            };
        }

        fn WhereQuery(comptime s: QState, comptime where_frag: []const u8, comptime Vs: []const type) type {
            return struct {
                const Self = @This();
                pub const Row = RowType(s);
                args: @Tuple(Vs),
                stmt: ?Stmt = null,
                // Conditions chain flat, so SQL precedence applies (AND binds
                // tighter than OR); grouping/parens are a later feature.
                pub fn andWhere(self: Self, comptime col: @EnumLiteral(), comptime op: Op, value: OutType(s, col)) WhereQuery(s, where_frag ++ " AND " ++ whereFrag(s, col, op), Vs ++ &[_]type{OutType(s, col)}) {
                    var args: @Tuple(Vs ++ &[_]type{OutType(s, col)}) = undefined;
                    inline for (0..Vs.len) |i| args[i] = self.args[i];
                    args[Vs.len] = value;
                    return .{ .args = args };
                }
                pub fn orWhere(self: Self, comptime col: @EnumLiteral(), comptime op: Op, value: OutType(s, col)) WhereQuery(s, where_frag ++ " OR " ++ whereFrag(s, col, op), Vs ++ &[_]type{OutType(s, col)}) {
                    var args: @Tuple(Vs ++ &[_]type{OutType(s, col)}) = undefined;
                    inline for (0..Vs.len) |i| args[i] = self.args[i];
                    args[Vs.len] = value;
                    return .{ .args = args };
                }
                pub fn orderby(self: Self, comptime col: @EnumLiteral(), comptime dir: Dir) OrderedQuery(s, where_frag, orderFrag(s, col, dir), Vs) {
                    return .{ .args = self.args };
                }
                /// At most `n` rows.
                pub fn limit(self: Self, n: u32) LimitedQuery(s, where_frag, null, Vs) {
                    return .{ .args = appendArg(Vs, self.args, i64, n) };
                }
                pub fn sql(self: Self) []const u8 {
                    _ = self;
                    return comptime B.finish(buildSql(s, where_frag, null));
                }
                pub fn next(self: *Self, db: *Db, allocator: std.mem.Allocator) !?Row {
                    return B.execNext(Row, self.sql(), &self.stmt, self.args, db, allocator);
                }
                pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
                    _ = allocator; // row data is caller-owned; nothing duped here
                    if (self.stmt) |stmt| stmt.deinit();
                    self.stmt = null;
                }
            };
        }

        fn OrderedQuery(comptime s: QState, comptime where_frag: ?[]const u8, comptime order_frag: []const u8, comptime Vs: []const type) type {
            return struct {
                const Self = @This();
                pub const Row = RowType(s);
                args: @Tuple(Vs),
                stmt: ?Stmt = null,
                // Deliberately no where(): WHERE cannot follow ORDER BY.
                /// At most `n` rows.
                pub fn limit(self: Self, n: u32) LimitedQuery(s, where_frag, order_frag, Vs) {
                    return .{ .args = appendArg(Vs, self.args, i64, n) };
                }
                pub fn sql(self: Self) []const u8 {
                    _ = self;
                    return comptime B.finish(buildSql(s, where_frag, order_frag));
                }
                pub fn next(self: *Self, db: *Db, allocator: std.mem.Allocator) !?Row {
                    return B.execNext(Row, self.sql(), &self.stmt, self.args, db, allocator);
                }
                pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
                    _ = allocator; // row data is caller-owned; nothing duped here
                    if (self.stmt) |stmt| stmt.deinit();
                    self.stmt = null;
                }
            };
        }

        fn appendArg(comptime Vs: []const type, args: @Tuple(Vs), comptime V: type, value: V) @Tuple(Vs ++ &[_]type{V}) {
            var res: @Tuple(Vs ++ &[_]type{V}) = undefined;
            inline for (0..Vs.len) |i| res[i] = args[i];
            res[Vs.len] = value;
            return res;
        }

        fn LimitedQuery(comptime s: QState, comptime where_frag: ?[]const u8, comptime order_frag: ?[]const u8, comptime Vs: []const type) type {
            const text = buildSql(s, where_frag, order_frag) ++ " LIMIT ?";
            return struct {
                const Self = @This();
                const Rows = RowsOf(RowType(s), text, Vs ++ &[_]type{i64});
                pub const Row = Rows.Row;
                args: @Tuple(Vs ++ &[_]type{i64}),
                stmt: ?Stmt = null,

                /// Leaves out the first `n` rows.
                pub fn offset(self: Self, n: u64) RowsOf(Row, text ++ " OFFSET ?", Vs ++ &[_]type{ i64, i64 }) {
                    return .{ .args = appendArg(Vs ++ &[_]type{i64}, self.args, i64, @intCast(n)) };
                }
                pub fn sql(_: Self) []const u8 {
                    return comptime B.finish(text);
                }
                pub fn next(self: *Self, db: *Db, allocator: std.mem.Allocator) !?Row {
                    return B.execNext(Row, self.sql(), &self.stmt, self.args, db, allocator);
                }
                /// The first row, for a query that is done with it.
                pub fn first(self: Self, db: *Db, allocator: std.mem.Allocator) !?Row {
                    var rows: Rows = .{ .args = self.args };
                    defer rows.deinit(allocator);
                    return rows.next(db, allocator);
                }
                pub fn deinit(self: *Self, _: std.mem.Allocator) void {
                    if (self.stmt) |stmt| stmt.deinit();
                    self.stmt = null;
                }
            };
        }

        /// A select nothing can be added to.
        fn RowsOf(comptime RowT: type, comptime text: []const u8, comptime Vs: []const type) type {
            return struct {
                const Self = @This();
                pub const Row = RowT;
                args: @Tuple(Vs),
                stmt: ?Stmt = null,
                pub fn sql(_: Self) []const u8 {
                    return comptime B.finish(text);
                }
                pub fn next(self: *Self, db: *Db, allocator: std.mem.Allocator) !?Row {
                    return B.execNext(Row, self.sql(), &self.stmt, self.args, db, allocator);
                }
                pub fn deinit(self: *Self, _: std.mem.Allocator) void {
                    if (self.stmt) |stmt| stmt.deinit();
                    self.stmt = null;
                }
            };
        }

        fn typesOf(comptime Args: type) []const type {
            comptime var res: []const type = &.{};
            for (metac.fields(Args)) |f| res = res ++ &[_]type{f.type};
            return res;
        }

        // ==== DML: insert / update / delete ================================
        // Single-table, comptime column lists, typed binds, same typestate
        // style as the select chain:
        //   Query.insertInto(T).values(.{...}).exec(db)
        //   Query.insertInto(T).orIgnore().values(.{...}).exec(db)
        //   Query.insertInto(T).values(.{...}).onConflict(.key).doUpdate(.{ .col }).exec(db)
        //   Query.insertInto(T).values(.{...}).onConflict(.{ .a, .b }).doNothing().exec(db)
        //   Query.insertInto(T).values(.{...}).returning(.id).fetch(db, alloc)
        //   Query.update(T).set(.{...}).where(...).exec(db)
        //   Query.delete(T).where(...).exec(db)
        // DML where() takes raw column names (there is no projection to alias).

        fn ColType(comptime T: type, comptime col: @EnumLiteral()) type {
            const name = @tagName(col);
            if (!@hasField(@FieldType(T, "data"), name)) {
                @compileError("Table '" ++ @tagName(T.name) ++ "' has no column '" ++ name ++ "'");
            }
            return columnZigType(T, name);
        }

        fn dmlWhereFrag(comptime T: type, comptime col: @EnumLiteral(), comptime op: Op) []const u8 {
            _ = ColType(T, col); // column-existence check
            return B.ident(@tagName(col)) ++ " " ++ opSql(op) ++ " ?";
        }

        /// The column names named by an anonymous `.{ .col = value, ... }` literal,
        /// validated against the table. Order = literal order = bind order.
        fn dmlCols(comptime T: type, comptime V: type) []const []const u8 {
            comptime var cols: []const []const u8 = &.{};
            for (metac.fields(V)) |f| {
                if (!@hasField(@FieldType(T, "data"), f.name)) {
                    @compileError("Table '" ++ @tagName(T.name) ++ "' has no column '" ++ f.name ++ "'");
                }
                cols = cols ++ &[_][]const u8{f.name};
            }
            if (cols.len == 0) @compileError("Empty column list.");
            return cols;
        }

        fn colTypes(comptime T: type, comptime cols: []const []const u8) []const type {
            comptime var ts: []const type = &.{};
            for (cols) |c| ts = ts ++ &[_]type{columnZigType(T, c)};
            return ts;
        }

        fn insertSql(comptime T: type, comptime cols: []const []const u8, comptime or_ignore: bool) []const u8 {
            comptime var res: []const u8 = (if (or_ignore) B.insert_ignore.prefix else "INSERT INTO ") ++ B.ident(@tagName(T.name)) ++ " (";
            for (cols, 0..) |c, i| {
                if (i != 0) res = res ++ ",";
                res = res ++ B.ident(c);
            }
            res = res ++ ") VALUES (";
            for (cols, 0..) |_, i| {
                if (i != 0) res = res ++ ",";
                res = res ++ "?";
            }
            return res ++ ")" ++ (if (or_ignore) B.insert_ignore.suffix else "");
        }

        fn updateSql(comptime T: type, comptime cols: []const []const u8, comptime where_frag: ?[]const u8) []const u8 {
            comptime var res: []const u8 = "UPDATE " ++ B.ident(@tagName(T.name)) ++ " SET ";
            for (cols, 0..) |c, i| {
                if (i != 0) res = res ++ ",";
                res = res ++ B.ident(c) ++ " = ?";
            }
            if (where_frag) |w| res = res ++ " WHERE " ++ w;
            return res;
        }

        fn deleteSql(comptime T: type, comptime where_frag: ?[]const u8) []const u8 {
            comptime var res: []const u8 = "DELETE FROM " ++ B.ident(@tagName(T.name));
            if (where_frag) |w| res = res ++ " WHERE " ++ w;
            return res;
        }

        /// The columns of an ON CONFLICT target, `.a` or `.{ .a, .b }`. They have
        /// to be what a PK, a Unique or a unique group is over, because the
        /// database looks for exactly such an index and would refuse at runtime.
        fn conflictTarget(comptime T: type, comptime target: anytype) []const []const u8 {
            const t = comptime ir.TableIrOf(T);
            const single = @TypeOf(target) == @EnumLiteral();
            comptime var names: []const []const u8 = &.{};
            if (single) {
                _ = ColType(T, target); // existence + not-a-relation
                names = &.{@tagName(target)};
            } else for (target) |col| {
                _ = ColType(T, col);
                names = names ++ &[_][]const u8{@tagName(col)};
            }
            if (names.len == 1) {
                for (t.columns) |c| {
                    if (std.mem.eql(u8, c.name, names[0]) and (c.pk or c.unique)) return names;
                }
            }
            for (t.uniques) |group| {
                if (sameSet(group, names)) return names;
            }
            for (t.indexes) |index| {
                if (!index.unique) continue;
                comptime var cols: []const []const u8 = &.{};
                for (index.columns) |c| cols = cols ++ &[_][]const u8{c.name};
                if (sameSet(cols, names)) return names;
            }
            comptime var list: []const u8 = "";
            for (names, 0..) |n, i| list = list ++ (if (i != 0) ", " else "") ++ n;
            @compileError("ON CONFLICT target '" ++ list ++ "' on table '" ++ @tagName(T.name) ++ "' has no uniqueness constraint (declare it Unique or PK, or as a unique group).");
        }

        fn contains(comptime names: []const []const u8, comptime name: []const u8) bool {
            for (names) |n| {
                if (std.mem.eql(u8, n, name)) return true;
            }
            return false;
        }

        fn sameSet(comptime a: []const []const u8, comptime b: []const []const u8) bool {
            if (a.len != b.len) return false;
            for (a) |n| {
                if (!contains(b, n)) return false;
            }
            return true;
        }

        fn conflictFrag(comptime target: []const []const u8) []const u8 {
            comptime var res: []const u8 = " ON CONFLICT(";
            for (target, 0..) |c, i| res = res ++ (if (i != 0) "," else "") ++ B.ident(c);
            return res ++ ")";
        }

        /// " ON CONFLICT(kid) DO UPDATE SET updated_at = excluded.updated_at"
        fn upsertFrag(comptime T: type, comptime cols: []const []const u8, comptime target: []const []const u8, comptime upd: anytype) []const u8 {
            const U = @TypeOf(upd);
            if (@typeInfo(U) != .@"struct" or !@typeInfo(U).@"struct".is_tuple or metac.fields(U).len == 0) {
                @compileError("doUpdate takes a non-empty tuple of column names, e.g. .{ .updated_at }");
            }
            comptime var res: []const u8 = conflictFrag(target) ++ " DO UPDATE SET ";
            comptime var seen: []const []const u8 = &.{};
            inline for (upd, 0..) |col, i| {
                if (@TypeOf(col) != @EnumLiteral()) {
                    @compileError("doUpdate entries must be column enum literals.");
                }
                const name = @tagName(col);
                _ = ColType(T, col);
                if (contains(target, name)) {
                    @compileError("doUpdate column '" ++ name ++ "' is in the conflict target; updating it from excluded is a bug.");
                }
                {
                    comptime var in_insert = false;
                    for (cols) |c| {
                        if (std.mem.eql(u8, c, name)) in_insert = true;
                    }
                    if (!in_insert) {
                        @compileError("doUpdate column '" ++ name ++ "' is not among the inserted values; excluded." ++ name ++ " would be its default/NULL.");
                    }
                }
                for (seen) |s| {
                    if (std.mem.eql(u8, s, name)) @compileError("Duplicate doUpdate column '" ++ name ++ "'.");
                }
                seen = seen ++ &[_][]const u8{name};
                if (i != 0) res = res ++ ",";
                res = res ++ B.ident(name) ++ " = excluded." ++ B.ident(name);
            }
            return res;
        }

        /// The RETURNING column list: a bare enum literal (scalar result) or a
        /// non-empty tuple of them (row-struct result). Sentinel-terminated names
        /// feed RetRow's @Type fields directly.
        fn retColsOf(comptime T: type, comptime spec: anytype) []const [:0]const u8 {
            if (@TypeOf(spec) == @EnumLiteral()) {
                _ = ColType(T, spec);
                return &.{@tagName(spec)};
            }
            const S = @TypeOf(spec);
            if (@typeInfo(S) != .@"struct" or !@typeInfo(S).@"struct".is_tuple or metac.fields(S).len == 0) {
                @compileError("returning takes a column enum literal or a non-empty tuple of them: .id or .{ .id, .updated_at }");
            }
            comptime var cols: []const [:0]const u8 = &.{};
            inline for (spec) |col| {
                if (@TypeOf(col) != @EnumLiteral()) {
                    @compileError("returning entries must be column enum literals.");
                }
                _ = ColType(T, col);
                for (cols) |c| {
                    if (std.mem.eql(u8, c, @tagName(col))) @compileError("Duplicate returning column '" ++ @tagName(col) ++ "'.");
                }
                cols = cols ++ &[_][:0]const u8{@tagName(col)};
            }
            return cols;
        }

        /// The result-row struct for a RETURNING clause: field names are the column
        /// names, field types come from the underlying columns (same construction
        /// as RowType).
        fn RetRow(comptime T: type, comptime rcols: []const [:0]const u8) type {
            comptime var names: [rcols.len][:0]const u8 = undefined;
            comptime var types: [rcols.len]type = undefined;
            for (rcols, 0..) |c, i| {
                names[i] = c;
                types[i] = columnZigType(T, c);
            }
            const field_names = names;
            const field_types = types;
            const attrs: [rcols.len]std.lang.Type.Struct.FieldAttributes = @splat(.{});
            return @Struct(.auto, null, &field_names, &field_types, &attrs);
        }

        fn returningSql(comptime rcols: []const [:0]const u8) []const u8 {
            comptime var res: []const u8 = " RETURNING ";
            for (rcols, 0..) |c, i| {
                if (i != 0) res = res ++ ",";
                res = res ++ B.ident(c);
            }
            return res;
        }

        fn ReturningFor(comptime T: type, comptime cols: []const []const u8, comptime base: []const u8, comptime spec: anytype) type {
            return ReturningQuery(T, cols, base, retColsOf(T, spec), @TypeOf(spec) == @EnumLiteral());
        }

        fn ReturningQuery(comptime T: type, comptime cols: []const []const u8, comptime base: []const u8, comptime rcols: []const [:0]const u8, comptime scalar: bool) type {
            return struct {
                const Self = @This();
                pub const Row = RetRow(T, rcols);
                pub const Out = if (scalar) columnZigType(T, rcols[0]) else Row;
                args: @Tuple(colTypes(T, cols)),
                pub fn sql(self: Self) []const u8 {
                    _ = self;
                    return comptime B.finish(base ++ returningSql(rcols));
                }
                /// Terminal executor. Text columns are duped with `allocator`
                /// (caller-owned), mirroring the select chain's next(). Null when
                /// OR IGNORE skipped the write — which, unlike last_insert_rowid(),
                /// stays correct under OR IGNORE / DO UPDATE.
                pub fn fetch(self: Self, db: *Db, allocator: std.mem.Allocator) !?Out {
                    const row = (try dbm.execDmlReturning(Row, self.sql(), self.args, db, allocator)) orelse return null;
                    return if (comptime scalar) @field(row, rcols[0]) else row;
                }
            };
        }

        fn UpsertDo(comptime T: type, comptime cols: []const []const u8, comptime target: []const []const u8) type {
            return struct {
                args: @Tuple(colTypes(T, cols)),
                /// The existing row stays as it is.
                pub fn doNothing(self: @This()) UpsertQuery(T, cols, conflictFrag(target) ++ " DO NOTHING") {
                    return .{ .args = self.args };
                }
                /// SET col = excluded.col for each listed column: the attempted
                /// insert's values win on conflict; unlisted columns keep the
                /// existing row's values.
                pub fn doUpdate(self: @This(), comptime upd: anytype) UpsertQuery(T, cols, upsertFrag(T, cols, target, upd)) {
                    return .{ .args = self.args };
                }
            };
        }

        fn UpsertQuery(comptime T: type, comptime cols: []const []const u8, comptime frag: []const u8) type {
            return struct {
                const Self = @This();
                args: @Tuple(colTypes(T, cols)),
                pub fn sql(self: Self) []const u8 {
                    _ = self;
                    return comptime B.finish(insertSql(T, cols, false) ++ frag);
                }
                pub fn exec(self: Self, db: *Db) !void {
                    return dbm.execDml(db, self.sql(), self.args);
                }
                pub fn returning(self: Self, comptime spec: anytype) ReturningFor(T, cols, insertSql(T, cols, false) ++ frag, spec) {
                    return .{ .args = self.args };
                }
            };
        }

        fn InsertQuery(comptime T: type, comptime cols: []const []const u8, comptime or_ignore: bool) type {
            return struct {
                const Self = @This();
                args: @Tuple(colTypes(T, cols)),
                pub fn sql(self: Self) []const u8 {
                    _ = self;
                    return comptime B.finish(insertSql(T, cols, or_ignore));
                }
                pub fn exec(self: Self, db: *Db) !void {
                    return dbm.execDml(db, self.sql(), self.args);
                }
                /// Upsert: insert, or update the chosen columns from excluded.* when
                /// a row with the same unique key exists. Mutually exclusive with
                /// orIgnore() — pick one conflict policy.
                pub fn onConflict(self: Self, comptime target: anytype) UpsertDo(T, cols, conflictTarget(T, target)) {
                    comptime if (or_ignore) @compileError("onConflict() cannot follow orIgnore(): pick one conflict policy.");
                    return .{ .args = self.args };
                }
                pub fn returning(self: Self, comptime spec: anytype) ReturningFor(T, cols, insertSql(T, cols, or_ignore), spec) {
                    return .{ .args = self.args };
                }
            };
        }

        fn InsertInto(comptime T: type, comptime or_ignore: bool) type {
            return struct {
                const Self = @This();
                /// INSERT OR IGNORE: a unique-constraint conflict becomes a silent
                /// no-op. Stage order mirrors the SQL, so it comes before values().
                pub fn orIgnore(self: Self) InsertInto(T, true) {
                    comptime if (or_ignore) @compileError("orIgnore() was already applied.");
                    _ = self;
                    return .{};
                }
                /// Columns omitted from the literal fall back to sqlite's defaults
                /// (e.g. an omitted INTEGER PRIMARY KEY gets the next rowid).
                pub fn values(self: Self, vals: anytype) InsertQuery(T, dmlCols(T, @TypeOf(vals)), or_ignore) {
                    _ = self;
                    var args: @Tuple(colTypes(T, dmlCols(T, @TypeOf(vals)))) = undefined;
                    inline for (metac.fields(@TypeOf(vals)), 0..) |f, i| {
                        args[i] = @field(vals, f.name);
                    }
                    return .{ .args = args };
                }
            };
        }

        fn UpdateSet(comptime T: type, comptime cols: []const []const u8) type {
            return struct {
                const Self = @This();
                args: @Tuple(colTypes(T, cols)),
                pub fn where(self: Self, comptime col: @EnumLiteral(), comptime op: Op, value: ColType(T, col)) UpdateWhere(T, cols, dmlWhereFrag(T, col, op), colTypes(T, cols) ++ &[_]type{ColType(T, col)}) {
                    var args: @Tuple(colTypes(T, cols) ++ &[_]type{ColType(T, col)}) = undefined;
                    inline for (0..cols.len) |i| args[i] = self.args[i];
                    args[cols.len] = value;
                    return .{ .args = args };
                }
                /// No where(): updates every row. Deliberate, but spell it out.
                pub fn sql(self: Self) []const u8 {
                    _ = self;
                    return comptime B.finish(updateSql(T, cols, null));
                }
                pub fn exec(self: Self, db: *Db) !void {
                    return dbm.execDml(db, self.sql(), self.args);
                }
            };
        }

        fn UpdateWhere(comptime T: type, comptime cols: []const []const u8, comptime where_frag: []const u8, comptime Vs: []const type) type {
            return struct {
                const Self = @This();
                args: @Tuple(Vs),
                pub fn andWhere(self: Self, comptime col: @EnumLiteral(), comptime op: Op, value: ColType(T, col)) UpdateWhere(T, cols, where_frag ++ " AND " ++ dmlWhereFrag(T, col, op), Vs ++ &[_]type{ColType(T, col)}) {
                    var args: @Tuple(Vs ++ &[_]type{ColType(T, col)}) = undefined;
                    inline for (0..Vs.len) |i| args[i] = self.args[i];
                    args[Vs.len] = value;
                    return .{ .args = args };
                }
                pub fn orWhere(self: Self, comptime col: @EnumLiteral(), comptime op: Op, value: ColType(T, col)) UpdateWhere(T, cols, where_frag ++ " OR " ++ dmlWhereFrag(T, col, op), Vs ++ &[_]type{ColType(T, col)}) {
                    var args: @Tuple(Vs ++ &[_]type{ColType(T, col)}) = undefined;
                    inline for (0..Vs.len) |i| args[i] = self.args[i];
                    args[Vs.len] = value;
                    return .{ .args = args };
                }
                pub fn sql(self: Self) []const u8 {
                    _ = self;
                    return comptime B.finish(updateSql(T, cols, where_frag));
                }
                pub fn exec(self: Self, db: *Db) !void {
                    return dbm.execDml(db, self.sql(), self.args);
                }
            };
        }

        fn UpdateTable(comptime T: type) type {
            return struct {
                pub fn set(self: @This(), vals: anytype) UpdateSet(T, dmlCols(T, @TypeOf(vals))) {
                    _ = self;
                    var args: @Tuple(colTypes(T, dmlCols(T, @TypeOf(vals)))) = undefined;
                    inline for (metac.fields(@TypeOf(vals)), 0..) |f, i| {
                        args[i] = @field(vals, f.name);
                    }
                    return .{ .args = args };
                }
            };
        }

        fn DeleteQuery(comptime T: type) type {
            return struct {
                const Self = @This();
                pub fn where(self: Self, comptime col: @EnumLiteral(), comptime op: Op, value: ColType(T, col)) DeleteWhere(T, dmlWhereFrag(T, col, op), &.{ColType(T, col)}) {
                    _ = self;
                    return .{ .args = .{value} };
                }
                /// No where(): deletes every row. Deliberate, but spell it out.
                pub fn sql(self: Self) []const u8 {
                    _ = self;
                    return comptime B.finish(deleteSql(T, null));
                }
                pub fn exec(self: Self, db: *Db) !void {
                    return dbm.execDml(db, self.sql(), .{});
                }
            };
        }

        fn DeleteWhere(comptime T: type, comptime where_frag: []const u8, comptime Vs: []const type) type {
            return struct {
                const Self = @This();
                args: @Tuple(Vs),
                pub fn andWhere(self: Self, comptime col: @EnumLiteral(), comptime op: Op, value: ColType(T, col)) DeleteWhere(T, where_frag ++ " AND " ++ dmlWhereFrag(T, col, op), Vs ++ &[_]type{ColType(T, col)}) {
                    var args: @Tuple(Vs ++ &[_]type{ColType(T, col)}) = undefined;
                    inline for (0..Vs.len) |i| args[i] = self.args[i];
                    args[Vs.len] = value;
                    return .{ .args = args };
                }
                pub fn orWhere(self: Self, comptime col: @EnumLiteral(), comptime op: Op, value: ColType(T, col)) DeleteWhere(T, where_frag ++ " OR " ++ dmlWhereFrag(T, col, op), Vs ++ &[_]type{ColType(T, col)}) {
                    var args: @Tuple(Vs ++ &[_]type{ColType(T, col)}) = undefined;
                    inline for (0..Vs.len) |i| args[i] = self.args[i];
                    args[Vs.len] = value;
                    return .{ .args = args };
                }
                pub fn sql(self: Self) []const u8 {
                    _ = self;
                    return comptime B.finish(deleteSql(T, where_frag));
                }
                pub fn exec(self: Self, db: *Db) !void {
                    return dbm.execDml(db, self.sql(), self.args);
                }
            };
        }

        pub const Query = struct {
            pub fn from(comptime alias: @EnumLiteral(), comptime T: type) FromQuery(fromState(alias, T)) {
                return .{};
            }
            /// A select the builder has no words for. `?` stands for a parameter,
            /// `args` is a tuple of typed values, and the columns fill the fields
            /// of `Row` in their order.
            pub fn raw(comptime Row: type, comptime text: []const u8, args: anytype) RowsOf(Row, text, typesOf(@TypeOf(args))) {
                var res: @Tuple(typesOf(@TypeOf(args))) = undefined;
                inline for (0..args.len) |i| res[i] = args[i];
                return .{ .args = res };
            }
            pub fn insertInto(comptime T: type) InsertInto(T, false) {
                comptime model.assertTable(T);
                return .{};
            }
            pub fn update(comptime T: type) UpdateTable(T) {
                comptime model.assertTable(T);
                return .{};
            }
            pub fn delete(comptime T: type) DeleteQuery(T) {
                comptime model.assertTable(T);
                return .{};
            }
        };
    };
}
