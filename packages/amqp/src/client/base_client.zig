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

//! The swap: how every mount makes the clients at the bottom of its stack,
//! below the circuit breaker and the durable fallback. KWSPEC's test client
//! in a `-Dtest-client` build, the real one otherwise; both factories make
//! `factory.Member`s, the same type either way. This is the only file of the
//! package that reads the build option, and it holds nothing but the swap.
//!
//! The choice is made inside `forMount`'s body, as it constructs: the
//! `forMount` the wiring above gets is this function in both builds, so
//! comparing it with either client's can't tell the builds apart.

const std = @import("std");
const factory = @import("factory.zig");

pub fn forMount(io: std.Io, allocator: std.mem.Allocator, mount: factory.Mount) anyerror!factory.Factory {
    const chosen = if (@import("test_client_option").test_client) @import("test_client.zig") else @import("amqp_client.zig");
    return chosen.forMount(io, allocator, mount);
}
