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

//! kw-config: secret-backed configuration values.
//!
//! Lets an application config schema declare typed fields whose values are
//! fetched at runtime from a SECRET-protocol store instead of the JSON file.
//! The JSON file carries only an `"@identifier"` reference per such field;
//! the plaintext never touches disk. Only the application's `main.zig` knows
//! about this package — drivers and the framework stay oblivious.
//!
//! Also home to `env.expand`: `${NAME}` environment expansion over a loaded
//! config value, for per-user paths that do not belong in a shared file.

const secret_field = @import("secret_field.zig");
const resolver = @import("resolver.zig");
pub const env = @import("env.zig");

pub const Secret = secret_field.Secret;
pub const Secretize = secret_field.Secretize;
pub const Resolved = secret_field.Resolved;
pub const snapshot = secret_field.snapshot;
pub const bindings = secret_field.bindings;
pub const Binding = secret_field.Binding;
pub const isSecret = secret_field.isSecret;
pub const containsSecret = secret_field.containsSecret;

pub const Resolver = resolver.Resolver;
pub const Options = resolver.Options;
pub const parseValue = resolver.parseValue;

comptime {
    @import("std").testing.refAllDecls(@This());
}
