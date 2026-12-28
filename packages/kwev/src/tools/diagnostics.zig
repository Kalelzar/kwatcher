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

//! Collected diagnostics. Library functions return bare error values; the
//! human-readable detail (which file, which driver) lands here so a headless
//! caller (the CLI, a daemon) decides where it goes instead of a global
//! logger deciding for it.

const std = @import("std");
const metac = @import("kw-core").meta;

pub const Diagnostics = struct {
    /// Single-threaded by design: only the coordinating thread appends —
    /// pool workers keep reporting through their task's `err`/result field.
    arena: std.mem.Allocator,
    messages: std.ArrayList(Message) = .empty,

    pub const Severity = enum { note, warning, err };

    pub const Message = struct {
        severity: Severity,
        text: []const u8,
    };

    pub fn init(arena: std.mem.Allocator) Diagnostics {
        return .{ .arena = arena };
    }

    pub fn add(
        self: *Diagnostics,
        severity: Severity,
        comptime fmt: []const u8,
        args: anytype,
    ) error{OutOfMemory}!void {
        const text = try self.arena.print(fmt, args);
        try self.messages.append(self.arena, .{ .severity = severity, .text = text });
    }

    pub fn note(self: *Diagnostics, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try self.add(.note, fmt, args);
    }

    pub fn warn(self: *Diagnostics, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try self.add(.warning, fmt, args);
    }

    pub fn err(self: *Diagnostics, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try self.add(.err, fmt, args);
    }
};

test "diagnostics collect severity and formatted text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag = Diagnostics.init(arena.allocator());
    try diag.note("plain", .{});
    try diag.warn("{s}: torn chunk, salvaged {d} record(s)", .{ "a.kwev", 3 });
    try diag.err("{s}: HDRA differs from the first input's", .{"b.kwev"});
    try std.testing.expectEqual(@as(usize, 3), diag.messages.items.len);
    try std.testing.expectEqual(Diagnostics.Severity.note, diag.messages.items[0].severity);
    try std.testing.expectEqualStrings("a.kwev: torn chunk, salvaged 3 record(s)", diag.messages.items[1].text);
    try std.testing.expectEqual(Diagnostics.Severity.err, diag.messages.items[2].severity);
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
