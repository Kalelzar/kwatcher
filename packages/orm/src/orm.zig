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

//! kw-orm: tables, queries and migrations declared in Zig, for any SQL
//! database a backend exists for (`kw-orm-sqlite`, `kw-orm-postgres`).
//!
//! Tables are declared with the `Table`/`PK`/`FK` markers (model.zig), which
//! know nothing about a database. Everything else is `Orm(Backend)`: the
//! reflection walk turns tables into a serializable IR (ir.zig) that the DDL
//! generator (generator.zig) renders, migration.zig compares two of them and
//! runner.zig applies the result. Queries are a typestate chain (query.zig).
//!
//! What a backend declares:
//!
//! | Declaration | |
//! |---|---|
//! | `Affinity` | enum of its column types |
//! | `affinityOf(T) ?Affinity` | the column type of a Zig type, null if it has none |
//! | `columnTypeSql(col)` | a column's type in DDL |
//! | `ident(name)` | a name as it stands in SQL, quoted if need be |
//! | `finish(sql)` | a complete statement; its parameters arrive as `?` |
//! | `insert_ignore` | `.prefix` up to the table name and `.suffix` of an insert that skips conflicts |
//! | `renderAddColumn(table, col)`, `renderRebuild(from, to)` | DDL that has no common form |
//! | `rebuild_recreates_indexes` | whether `renderRebuild` leaves the table with the indexes of `to` |
//! | `Db`, `Stmt` | connection and open statement; `Db` has `exec`, `execAll`, `lastError` |
//! | `execDml`, `execDmlReturning`, `execNext` | running statements |
//! | `beginMigration`, `commitMigration`, `rollbackMigration` | the runner's transaction |

pub const model = @import("model.zig");
pub const Ir = @import("ir.zig").Ir;
pub const Generator = @import("generator.zig").Generator;
pub const Migration = @import("migration.zig").Migration;
pub const Runner = @import("runner.zig").Runner;
pub const QueryOf = @import("query.zig").QueryOf;
pub const meta = @import("meta_compat.zig");

/// The ORM on the backend `B`.
pub fn Orm(comptime B: type) type {
    return struct {
        pub const model = @import("model.zig");
        pub const ir = Ir(B);
        pub const generator = Generator(B);
        pub const migration = Migration(B);
        pub const runner = Runner(B);
        pub const query = QueryOf(B);
    };
}

test {
    meta.refAllDeclsRecursive(model);
}
