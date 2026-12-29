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

//! Build-time wiring for an app's postgres migrations: the modules
//! `"kw-postgres--snapshot"` and `"kw-postgres--migrations"`. See kw-sql's file of
//! the same name.

const std = @import("std");

pub fn wire(b: *std.Build, app: *std.Build.Module, migrations_dir: []const u8) void {
    @import("kw_sql").build_migrations.wire(b, app, "kw-postgres", migrations_dir);
}
