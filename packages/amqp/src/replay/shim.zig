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
const dep = @import("kw-core").deps;

/// Type-erased handle for queueing an amqp replay pass.
pub const ReplayShim = struct {
    pub const ReplayExtra = struct { inj: ?*dep.DepCtx = null };

    _replayFn: *const fn (*anyopaque, ReplayExtra) anyerror!void,
    _ctx: *anyopaque,

    pub fn replay(self: @This(), extra: ReplayExtra) !void {
        return self._replayFn(self._ctx, extra);
    }
};

/// Adapts the real amqp Scheduler's `replay` to the type-erased shim.
pub fn ReplayBridge(comptime RealScheduler: type) type {
    return struct {
        real: RealScheduler,

        fn replayImpl(ctx: *anyopaque, extra: ReplayShim.ReplayExtra) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.real.replay(.{ .inj = extra.inj });
        }

        pub fn toShim(self: *@This()) ReplayShim {
            return .{ ._replayFn = &replayImpl, ._ctx = @ptrCast(self) };
        }
    };
}

/// DI factory wrapper that lazily creates a `ReplayBridge` on first
/// request.
pub fn ReplayShimCtx(comptime RealScheduler: type) type {
    const BridgeType = ReplayBridge(RealScheduler);
    return struct {
        bridge: ?BridgeType = null,

        pub fn replayShimFac(self: *@This(), real_sched: RealScheduler) ReplayShim {
            if (self.bridge == null) {
                self.bridge = .{ .real = real_sched };
            }
            return self.bridge.?.toShim();
        }
    };
}

comptime {
    std.testing.refAllDecls(@This());
}
