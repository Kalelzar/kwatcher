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

/// DDL for the backend `B`.
pub fn Generator(comptime B: type) type {
    return struct {
        const ir = Ir(B);

        // Rendering: IR -> DDL. Pure functions over IR data; no type information.
        // The migration differ will reuse these to render rebuilt tables.

        fn actionSql(a: ir.FkAction) []const u8 {
            return switch (a) {
                .no_action => "NO ACTION",
                .restrict => "RESTRICT",
                .set_null => "SET NULL",
                .set_default => "SET DEFAULT",
                .cascade => "CASCADE",
            };
        }

        pub fn renderColumn(comptime col: ir.ColumnIr) []const u8 {
            comptime var res: []const u8 = B.ident(col.name) ++ " " ++ B.columnTypeSql(col);
            if (col.pk) res = res ++ " PRIMARY KEY";
            if (col.unique) res = res ++ " UNIQUE";
            if (col.fk) |fk| {
                res = res ++ " REFERENCES " ++ B.ident(fk.table) ++ "(" ++ B.ident(fk.column) ++ ")";
                if (fk.on_delete != .no_action) res = res ++ " ON DELETE " ++ actionSql(fk.on_delete);
                if (fk.on_update != .no_action) res = res ++ " ON UPDATE " ++ actionSql(fk.on_update);
            }
            if (!col.nullable) res = res ++ " NOT NULL";
            return res;
        }

        /// Table-level constraint clauses, leading comma included ("" when none):
        /// ",UNIQUE(a,b),UNIQUE(c,d)". Shared by renderTable and the migration
        /// rebuild recipe, which builds its own CREATE TABLE body.
        pub fn renderUniqueClauses(comptime t: ir.TableIr) []const u8 {
            comptime var res: []const u8 = "";
            for (t.uniques) |g| {
                res = res ++ ",UNIQUE(";
                for (g, 0..) |c, i| {
                    if (i != 0) res = res ++ ",";
                    res = res ++ B.ident(c);
                }
                res = res ++ ")";
            }
            return res;
        }

        pub fn renderTable(comptime t: ir.TableIr) []const u8 {
            comptime var res: []const u8 = "CREATE TABLE IF NOT EXISTS " ++ B.ident(t.name) ++ "(";
            for (t.columns, 0..) |col, i| {
                if (i != 0) res = res ++ ",";
                res = res ++ renderColumn(col);
            }
            return res ++ renderUniqueClauses(t) ++ ")";
        }

        pub fn renderIndex(comptime table: []const u8, comptime index: model.Index) []const u8 {
            comptime var res: []const u8 = (if (index.unique) "CREATE UNIQUE INDEX IF NOT EXISTS " else "CREATE INDEX IF NOT EXISTS ") ++
                B.ident(index.name) ++ " ON " ++ B.ident(table) ++ "(";
            for (index.columns, 0..) |c, i| {
                if (i != 0) res = res ++ ",";
                res = res ++ B.ident(c.name) ++ (if (c.desc) " DESC" else "");
            }
            return res ++ ");\n";
        }

        /// The statements for a table's indexes, "" if it has none.
        pub fn renderIndexes(comptime t: ir.TableIr) []const u8 {
            comptime var res: []const u8 = "";
            for (t.indexes) |index| res = res ++ renderIndex(t.name, index);
            return res;
        }

        pub fn IndexGen(comptime Tbl: type) []const u8 {
            return comptime renderIndexes(ir.TableIrOf(Tbl));
        }

        pub fn TableGen(comptime Tbl: type) []const u8 {
            return comptime renderTable(ir.TableIrOf(Tbl));
        }
    };
}
