// This file is part of the kwatcher project.
// Copyright (C) 2025-2026 Borislav Atanasov
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");

/// Inherited by every series in a server capture, independently of its source.
pub const Labels = struct {
    client_name: []const u8,
    client_id: []const u8,
    host: []const u8,
};

pub const unknown = "unknown";

/// Optional static dependency, resolved once at server startup. A live source
/// borrows a server-lifetime owner and copies the current ID into scratch,
/// synchronizing with reassignment. The caller always owns the captured ID.
pub const ClientIdSource = union(enum) {
    fixed: []const u8,
    live: struct {
        owner: *anyopaque,
        copy: *const fn (*anyopaque, std.Io, std.mem.Allocator, []const u8) std.mem.Allocator.Error![]const u8,
    },

    pub fn capture(self: ClientIdSource, io: std.Io, scratch: std.mem.Allocator, client_name: []const u8) ![]const u8 {
        return switch (self) {
            .fixed => |id| scratch.dupe(u8, id),
            .live => |source| source.copy(source.owner, io, scratch, client_name),
        };
    }
};
