// This file is part of the kwatcher project.
// Copyright (C) 2025-2026 Borislav Atanasov
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const metrics = @import("route_metric_bindings.zig");

pub const Label = struct { key: []const u8, value: []const u8 };

pub const Sample = struct {
    definition: metrics.Definition,
    value: union(enum) {
        unsigned: u64,
        histogram: struct { buckets: []const u64, count: u64, sum: u64 },
    },
};

pub const Group = struct {
    /// A stable binding qualifier, not a worker or DI request scope.
    scope: []const u8 = "all",
    labels: []const Label,
    samples: []const Sample,
};

/// Optional startup check for sources with a fixed namespace and label set.
/// Labels must be supplied in the namespace's declared order.
pub const Identity = struct {
    namespace: []const u8,
    labels: []const Label,

    pub fn eql(a: Identity, b: Identity) bool {
        if (!std.mem.eql(u8, a.namespace, b.namespace) or a.labels.len != b.labels.len) return false;
        for (a.labels, b.labels) |l, r| {
            if (!std.mem.eql(u8, l.key, r.key) or !std.mem.eql(u8, l.value, r.value)) return false;
        }
        return true;
    }
};

/// Opt-in adapter for a server-lifetime owned component. Erasure is only on
/// the collection path: recording still goes directly to typed owner cells.
/// `read` uses capture arena storage and must not invoke DI or I/O.
pub const Source = struct {
    owner: *const anyopaque,
    read: *const fn (*const anyopaque, std.mem.Allocator) std.mem.Allocator.Error!?Group,
    scope: []const u8 = "all",
    identity: ?Identity = null,
};
