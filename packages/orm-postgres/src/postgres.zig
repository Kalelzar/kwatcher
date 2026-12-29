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

//! kw-orm-postgres: kw-orm on Postgres, over pg.zig.
//!
//! The DSL, the query builder and the migrations are kw-orm's. Here are the
//! connection (db.zig), column types Zig has none for (types.zig) and what
//! Postgres does its own way (backend.zig).

const std = @import("std");
const kw_orm = @import("kw-orm");

pub const pg = @import("pg");
pub const Backend = @import("backend.zig");
const O = kw_orm.Orm(Backend);

pub const model = O.model;
pub const ir = O.ir;
pub const generator = O.generator;
pub const migration = O.migration;
pub const runner = O.runner;
pub const query = O.query;
pub const db = @import("db.zig");
pub const types = @import("types.zig");

// Schema declaration.
pub const Table = model.Table;
pub const External = model.External;
pub const PK = model.PK;
pub const FK = model.FK;
pub const Unique = model.Unique;
pub const OnDelete = model.OnDelete;
pub const OnUpdate = model.OnUpdate;
pub const Cascade = model.Cascade;
pub const FkAction = model.FkAction;
pub const PrimaryOf = model.PrimaryOf;

// Column types.
pub const Uuid = types.Uuid;
pub const Timestamp = types.Timestamp;
pub const Json = types.Json;

// Schema IR + reflection.
pub const Affinity = ir.Affinity;
pub const FkIr = ir.FkIr;
pub const ColumnIr = ir.ColumnIr;
pub const TableIr = ir.TableIr;
pub const Schema = ir.Schema;
pub const TableIrOf = ir.TableIrOf;
pub const SchemaIr = ir.SchemaIr;

// DDL generation.
pub const renderTable = generator.renderTable;
pub const TableGen = generator.TableGen;
pub const IndexGen = generator.IndexGen;

// Migrations.
pub const MigrationOp = migration.MigrationOp;
pub const diff = migration.diff;
pub const renderMigration = migration.renderMigration;
pub const checkTable = Backend.checkTable;

// Query building.
pub const Query = query.Query;
pub const Op = query.Op;
pub const Dir = query.Dir;

// Connection.
pub const Db = db.Db;
pub const Stmt = db.Stmt;

test {
    _ = types;
    _ = @import("tests.zig");
}
