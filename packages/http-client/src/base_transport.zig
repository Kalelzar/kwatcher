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

//! The swap: how every mount constructs the transport at the bottom of its
//! stack, the KWSPEC test client in a `-Dtest-client` build and the real one
//! otherwise. Both construct a `transport.Owned`, the same type either way.
//! This is the only file of the package that reads the build option, and it
//! holds nothing but the swap: `default.zig` checks both at comptime (see
//! "The test-client build" there).
//!
//! The choice is made inside `forMount`'s body, as it constructs. The
//! `forMount` that the wiring above gets is this function in both builds, so
//! comparing it with either transport's can't tell the builds apart.

const std = @import("std");
const transport = @import("transport.zig");

pub fn forMount(io: std.Io, allocator: std.mem.Allocator, conf: *const @import("config.zig").Config, mount: transport.Mount) anyerror!transport.Owned {
    const chosen = if (@import("test_client_option").test_client) @import("test_transport.zig") else @import("std_transport.zig");
    return chosen.forMount(io, allocator, conf, mount);
}
