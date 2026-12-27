// This file is part of the kwatcher project.
//
// Copyright (C) 2026 Borislav Atanasov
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

const dep = @import("kw-core").deps;

/// Announce at startup instead of waiting (up to a heartbeat period) for
/// the first `client_live` tick to notice we're unregistered. The
/// heartbeat timer remains the liveness signal and the re-registration
/// recovery path.
pub fn @"START @client-announce"(inj: *dep.DepCtx) !void {
    const scheduler = try inj.require(@import("client_registration.zig").Scheduler);
    try scheduler.publish(.{ .@"client-announce" = .{} }, .{ .inj = inj });
}
