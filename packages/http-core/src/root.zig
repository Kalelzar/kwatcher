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

//! kw-http-core — the shared HTTP kernel.
//!
//! Pieces both HTTP drivers consume without depending on each other: today
//! the route-string grammar (one lexer + parser; kw-http's `RouteGen` and
//! kw-http-client's flattener are per-driver generation stages on top of the
//! shared AST). Future residents: the content-type codec contract and other
//! wire-format goodies shared between ingress formatters and egress codecs.

pub const grammar = @import("grammar.zig");

comptime {
    @import("std").testing.refAllDecls(@This());
}
