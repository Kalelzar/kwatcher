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

/// FIXME: I feel like this file is way too unfocused.
/// a meta subfolder with more focused grouping could be nice.
/// Also, it is not clear why this is different from meta.zig?
const std = @import("std");
const metac = @import("meta_compat.zig");
const PersistentAllocator = @import("../mem/mem.zig").PersistentAllocator;
const meta = @import("meta.zig");
const klib = @import("klib");

const dep = @import("../dep.zig");

const InternFmtCache = @import("intern_fmt_cache.zig");
const resolver = @import("resolver.zig");
const arc = @import("arc.zig");

/// The options required to construct a driver.
pub const DriverOptions = union(enum) {
    key: @EnumLiteral(),
    config_path: []const u8,
    listen: bool,
    jobs: comptime_int,
    routes: []const type,
    error_handler: type,
};

/// A builder for a driver.
/// Your driver should hand this out to the user.
/// If you are the user; you are very lost.
pub fn DriverBuilder(comptime Driver: anytype, comptime requires_config: bool) type {
    const Opts = DriverOptions;
    return struct {
        opts: []Opts,
        const Self = @This();

        fn extend(comptime self: Self, comptime other: Opts) Self {
            comptime {
                const opts = blk: {
                    var opts: [self.opts.len + 1]Opts = undefined;
                    for (self.opts, 0..) |o, i| {
                        opts[i] = o;
                    }
                    opts[self.opts.len] = other;
                    break :blk opts;
                };
                return .{
                    .opts = @constCast(&opts),
                };
            }
        }

        pub fn new(comptime key: @EnumLiteral()) Self {
            comptime {
                const opts: [1]Opts = .{
                    .{ .key = key },
                };
                return .{ .opts = @constCast(&opts) };
            }
        }

        pub fn config(comptime self: Self, comptime config_path: []const u8) Self {
            return self.extend(.{ .config_path = config_path });
        }

        pub fn listen(comptime self: Self, comptime v: bool) Self {
            return self.extend(.{ .listen = v });
        }

        pub fn jobs(comptime self: Self, comptime v: comptime_int) Self {
            return self.extend(.{ .jobs = v });
        }

        pub fn routes(comptime self: Self, comptime v: []const type) Self {
            return self.extend(.{ .routes = v });
        }

        pub fn error_handler(comptime self: Self, comptime v: type) Self {
            return self.extend(.{ .error_handler = v });
        }

        pub fn build(comptime self: Self) *const fn (comptime u12) type {
            var has_key = false;
            var k: @EnumLiteral() = .none;
            var config_path: []const u8 = "";
            var has_config = false;
            var j: comptime_int = 0;
            var ltn = false;
            var rts: []const type = &.{};
            var eh: type = void;

            comptime {
                for (self.opts) |opts| {
                    switch (opts) {
                        .key => |kk| {
                            has_key = true;
                            k = kk;
                        },
                        .config_path => |c| {
                            has_config = true;
                            config_path = c;
                        },
                        .listen => |l| ltn = l,
                        .jobs => |jb| j = jb,
                        .routes => |r| rts = rts ++ r,
                        .error_handler => |e| eh = e,
                    }
                }

                if (!has_key) {
                    @compileError("A driver always needs a key!");
                }

                if (has_config != requires_config) {
                    if (requires_config) {
                        @compileError("A driver requires a config.");
                    } else {
                        @compileError("A driver does not require a config.");
                    }
                }

                if (ltn and j <= 0) {
                    @compileError("Cannot listen with 0 or less jobs.");
                }

                if (j >= 1 and !ltn) {
                    @compileError("Cannot have 1 or more jobs if not listening");
                }

                if (rts.len == 0) {
                    //                    @compileError("No routes");
                    // TODO: Decide if the error above should be enforeced or if 0 route drivers are ok.
                }

                if (requires_config) {
                    return Driver(k, config_path, ltn, j, rts, eh);
                } else {
                    return Driver(k, ltn, j, rts, eh);
                }
            }
        }
    };
}

/// The route enum of a driver with no routes (see `EnumerateRoutes`).
pub const EmptyRoutes = enum(noreturn) {};

/// Create an enum of all route ids of the given routes.
/// Gives us a free uniqueness check.
pub fn EnumerateRoutes(comptime Routes: []const type) type {
    // 0.17: an empty exhaustive enum must be backed by `noreturn`, and
    // `[0]noreturn` is not a type; one shared empty enum serves every
    // route-less driver.
    if (Routes.len == 0) return EmptyRoutes;
    const Tag = meta.UIntShrink(Routes.len);
    var names: [Routes.len][:0]const u8 = undefined;
    var values: [Routes.len]Tag = undefined;

    var i: u64 = 0;

    inline for (Routes) |R| {
        defer i += 1;
        names[i] = @ptrCast(R.id ++ .{0});
        values[i] = i;
    }

    const field_names = names;
    const field_values = values;
    return @Enum(Tag, .exhaustive, &field_names, &field_values);
}

/// Constructs a union of all CallContexts of the routes.
/// Keyed by  route id.
pub fn UniteCallContext(comptime Routes: []const type) type {
    // We should accept this from outside. Yes, it makes calling it uglier.
    // No, we should not torture the compiler.
    const E = EnumerateRoutes(Routes);
    var names: [Routes.len][:0]const u8 = undefined;
    var types: [Routes.len]type = undefined;

    var i: u64 = 0;

    inline for (Routes) |R| {
        defer i += 1;
        names[i] = @ptrCast(R.id ++ .{0});
        types[i] = R.CallContext;
    }

    const field_names = names;
    const field_types = types;
    const attrs: [Routes.len]std.lang.Type.Union.FieldAttributes = @splat(.{});
    return @Union(.auto, E, &field_names, &field_types, &attrs);
}

// FIXME: This desperately needs a better name.
/// Swaps the ith element of a comptime list... By rebuilding the whole thing.
/// TODO: Figure out a better way that doesn't commit warcrimes against the eval branch quota.
pub fn Mod(comptime T: type, comptime i: usize, comptime As: []const T, comptime B: T) []const T {
    const buf = comptime blk: {
        @setEvalBranchQuota(As.len * 200 + 2000);
        var buf: [As.len]T = undefined;
        for (As, 0..) |A, j| {
            buf[j] = if (i == j) B else A;
        }
        break :blk buf;
    };
    return &buf;
}

/// Consturcts a new set that contains all the elements in As and all elements in Bs that are not in As.
/// T must support the `==` operator.
/// For a generic version see SetUnionEql
/// Quirk: If As contains any duplicates then they are retained.
/// Duplicate in Bs are skipped.
pub inline fn SetUnion(comptime T: type, comptime As: []const T, comptime Bs: []const T) []const T {
    @setEvalBranchQuota((As.len + Bs.len) * 300);
    const Ctx = struct {
        pub fn eql(a: T, b: T) bool {
            return a == b;
        }
    };

    return SetUnionEql(T, As, Bs, Ctx);
}

/// Consturcts a new set that contains all the elements in As and all elements in Bs that are not in As.
/// For a version that assumes `==` see SetUnion
/// Quirk: If As contains any duplicates then they are retained.
/// Duplicate in Bs are skipped.
pub fn SetUnionEql(comptime T: type, comptime As: anytype, comptime Bs: anytype, comptime EqlCtx: type) []const T {
    @setEvalBranchQuota((As.len + Bs.len) * 200);
    comptime var len: usize = 0;
    const buf = comptime blk: {
        var buf: [As.len + Bs.len]T = undefined;
        for (As, 0..) |A, i| {
            buf[i] = A;
            len += 1;
        }
        outer: for (Bs) |B| {
            for (0..len) |j| {
                if (EqlCtx.eql(buf[j], B)) continue :outer;
            }
            buf[len] = B;
            len += 1;
        }
        break :blk buf;
    };

    return buf[0..len];
}

/// Merges al the dependencies of the given routes into a deduplicated list.
pub fn MergeDeps(comptime Routes: []const type, comptime extra: []const type) []const type {
    // The dedup scan is quadratic in the total dependency count; scale the
    // quota with the input instead of letting large route sets hit the
    // default 1000-branch ceiling.
    comptime var total: usize = extra.len;
    inline for (Routes) |R| total += R.Dependencies.len;
    @setEvalBranchQuota(total * total * 4 + 2000);
    comptime var len: usize = 0;
    const buf = comptime blk: {
        var buf: [8192]type = undefined;
        for (Routes) |R| {
            // FIXME: We really do need to keep the source of these dependencies. We have it and just throw it away.
            // Right now a missing dependency gives a rather unhelpful error.
            deps: for (R.Dependencies) |D| {
                // FIXME: This shouldn't deduplicate here maybe? Doing it once at the edge is probably cheaper
                // branch quote wise.
                for (0..len) |i| {
                    if (buf[i] == D) continue :deps;
                }
                buf[len] = D;
                len += 1;
            }
        }
        deps: for (extra) |D| {
            for (0..len) |i| {
                if (buf[i] == D) continue :deps;
            }
            buf[len] = D;
            len += 1;
        }

        break :blk buf;
    };

    return buf[0..len];
}

/// Constructs a comptime-known map of the route ids of a given route.
/// Can be useful if you need to look up a route id enum from a string.
/// ...TODO; Check if this provides any value over std.meta.stringToEnum.
pub fn RouteMap(comptime Routes: []const type) std.StaticStringMap(EnumerateRoutes(Routes)) {
    const E = EnumerateRoutes(Routes);
    const kvs = comptime blk: {
        var kvs: [Routes.len]struct { []const u8, E } = undefined;
        for (Routes, 0..) |R, i| {
            kvs[i] = .{ R.id, @field(E, R.id) };
        }
        break :blk &kvs;
    };
    return .initComptime(kvs);
}

// FIXME: All these templates are only used by AMQP. They probably belong there.
/// Encodes a dynamic template that is free-standing.
/// i.e the value can be safely replaced because nothing is depending on it.
pub fn FreeTemplate(
    comptime Context: type,
    comptime key: []const u8,
    comptime fmt: []const u8,
    comptime params: []const []const u8,
) type {
    const Resolver = resolver.Resolver(Context);
    const types = comptime blk: {
        var types: [params.len]type = undefined;
        for (0..params.len) |i| {
            types[i] = Resolver.resolveType(params[i]);
        }

        break :blk &types;
    };

    const ArgType = @Tuple(types);

    return struct {
        pub const TemplateType = .free;
        pub fn get(_: @This(), inj: *dep.DepCtx, _: std.mem.Allocator) ![]const u8 {
            const cache = try inj.require(*InternFmtCache);
            const ctx = try inj.require(*Context);

            var args: ArgType = undefined;
            inline for (0..params.len) |i| {
                args[i] = try Resolver.resolve(inj, params[i], ctx);
            }

            const lease = try cache.internFmtWithLease(key, fmt, args);
            defer if (lease.old) |o| lease.allocator.?.free(o);

            return lease.new;
        }
    };
}

/// Encodes a dynamic template that is linked to another template.
/// i.e the value is stored in another route.
pub fn LinkedTemplate(
    comptime key: []const u8,
) type {
    return struct {
        pub const TemplateType = .linked;
        pub fn get(_: @This(), _: *dep.DepCtx, _: std.mem.Allocator) ![]const u8 {
            return key;
        }
    };
}

const DTCtx = struct {
    pub fn deinit(_: *DTCtx, r: *DTR) void {
        r.alloc.free(r.value);
    }
};
const DTR = struct {
    value: []const u8,
    invariant: u64,
    alloc: std.mem.Allocator,
};

pub const DTValue = arc.ArcCtx(DTR, DTCtx);

/// Encodes a dynamic template that needs to retain it's value for more than one operation
/// and to keep the value alive until all users have switched to the newer version.
pub fn DependantTemplate(
    comptime Context: type,
    comptime key: []const u8,
    comptime fmt: []const u8,
    comptime params: []const []const u8,
) type {
    _ = key;
    const Resolver = resolver.Resolver(Context);
    const types = comptime blk: {
        var types: [params.len]type = undefined;
        for (0..params.len) |i| {
            types[i] = Resolver.resolveType(params[i]);
        }

        break :blk &types;
    };

    const ArgType = @Tuple(types);

    return struct {
        pub const TemplateType = .dependant;
        revision: ?arc.ArcSwap(DTR, DTCtx) = null,

        /// Its route is the process's, so the next application begins without
        /// a value of this one.
        pub fn deinit(self: *@This()) void {
            if (self.revision) |*r| {
                r.deinit();
                self.revision = null;
            }
        }

        pub fn get(self: *@This(), inj: *dep.DepCtx, alloc: std.mem.Allocator) !*DTValue {
            const ctx = try inj.require(*Context);
            if (self.revision == null) {
                self.revision = try .init(try inj.require(std.Io), alloc, 8);
            }

            var args: ArgType = undefined;
            inline for (0..params.len) |i| {
                args[i] = try Resolver.resolve(inj, params[i], ctx);
            }

            var hasher = std.hash.Wyhash.init(0);
            std.hash.autoHashStrat(&hasher, args, .DeepRecursive);
            const invariant = hasher.final();
            const latest = self.revision.?.get();
            if (latest) |l| {
                if (l.data.data.invariant == invariant) {
                    return l;
                } else {
                    self.revision.?.next(.{
                        .invariant = invariant,
                        .value = try alloc.print(fmt, args),
                        .alloc = alloc,
                    });
                    return self.revision.?.get().?;
                }
            }
            self.revision.?.next(.{
                .invariant = invariant,
                .value = try alloc.print(fmt, args),
                .alloc = alloc,
            });
            return self.revision.?.get().?;
        }
    };
}

/// Encodes a template with an unchanging value.
pub fn ComptimeTemplate(
    comptime raw: []const u8,
) type {
    return struct {
        pub const TemplateType = .constant;
        pub inline fn get(_: @This(), _: *dep.DepCtx, _: std.mem.Allocator) ![]const u8 {
            return raw;
        }
    };
}

// Ref all decls — instantiate the template generics (the route/driver builder
// helpers are exercised by the driver packages with real Routes).
comptime {
    metac.refAllDeclsRecursive(@This());
    const Ctx = struct { x: u8 };
    metac.refAllDeclsRecursive(FreeTemplate(Ctx, "k", "{d}", &.{"x"}));
    metac.refAllDeclsRecursive(DependantTemplate(Ctx, "k", "{d}", &.{"x"}));
    metac.refAllDeclsRecursive(LinkedTemplate("k"));
    metac.refAllDeclsRecursive(ComptimeTemplate("k"));
    _ = DTValue;
}

test "a dependant template has nothing left of an application that is over" {
    var template: DependantTemplate(struct { x: u8 }, "k", "{d}", &.{"x"}) = .{};
    template.revision = try .init(std.testing.io, std.testing.allocator, 8);
    template.revision.?.next(.{
        .invariant = 0,
        .value = try std.testing.allocator.dupe(u8, "1"),
        .alloc = std.testing.allocator,
    });
    template.deinit();
    // That of the next application, which ended before it took a value.
    template.deinit();
}
