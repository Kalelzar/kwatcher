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

pub const std = @import("std");
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;
pub const klib = @import("klib");
pub const dep = @import("kw-core").deps;
const EventPropertiesEx = @import("kw-core").event.ExtendedProperties;

pub fn WithLatency(comptime routes: []const type) []type {
    if (comptime routes.len == 0) return routes;
    const H = struct {
        pub fn LatencyHandler(comptime HandlerFac: anytype) type {
            return struct {
                pub fn make(comptime Base: type) type {
                    const Handler = HandlerFac(Base);
                    return struct {
                        pub const CallContext = Handler.CallContext;
                        pub const Dependencies = Handler.Dependencies ++ .{TaggedAllocator};

                        pub fn call(
                            inj: *dep.DepCtx,
                            ctx: CallContext,
                            evprop: EventPropertiesEx,
                        ) klib.meta.Return(Handler.call) {
                            const start = std.time.microTimestamp();
                            const alloc = try (try inj.require(TaggedAllocator)).allocatorFor("middleware:latency");
                            const rname = try Handler.name(inj);
                            defer alloc.free(rname);
                            _ = start;
                            // defer metrics.latency(name, std.time.microTimestamp() - start) catch {};
                            return @call(.auto, Handler.call, .{ inj, ctx, evprop });
                        }

                        pub inline fn name(inj: *dep.DepCtx) ![]const u8 {
                            return @call(.auto, Handler.name, .{inj});
                        }
                    };
                }
            };
        }
    };

    comptime var nroutes: [routes.len]type = undefined;

    inline for (routes, 0..) |R, i| {
        nroutes[i] = R.wrap(H.LatencyHandler);
    }

    const out = nroutes;
    return &out;
}
