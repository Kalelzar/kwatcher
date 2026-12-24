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

/// Strict-then-lenient JSON decode: parse strictly first; on failure, warn
/// and retry ignoring unknown fields (last duplicate wins). This is the
/// schema-drift convention the AMQP consumer established — a peer adding a
/// field must not break us, but we want to hear about it in the logs. The body
/// stays out of them: it may hold a token or a secret.
///
/// Parses leaky: `allocator` is expected to be an arena/scoped allocator
/// whose reset frees the result wholesale.
pub fn parseLenient(comptime T: type, allocator: std.mem.Allocator, slice: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, allocator, slice, .{}) catch |e| blk: {
        std.log.warn(
            "Error encountered while parsing schema {s}: {} ({d} bytes)",
            .{ @typeName(T), e, slice.len },
        );
        break :blk try std.json.parseFromSliceLeaky(T, allocator, slice, .{
            .duplicate_field_behavior = .use_last,
            .ignore_unknown_fields = true,
        });
    };
}

test "strict parse passes clean input through" {
    const T = struct { a: u32, b: []const u8 };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try parseLenient(T, arena.allocator(),
        \\{"a": 1, "b": "two"}
    );
    try std.testing.expectEqual(@as(u32, 1), v.a);
    try std.testing.expectEqualStrings("two", v.b);
}

test "unknown fields fall back to lenient parse" {
    const T = struct { a: u32 };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try parseLenient(T, arena.allocator(),
        \\{"a": 3, "added_by_newer_peer": true}
    );
    try std.testing.expectEqual(@as(u32, 3), v.a);
}

test "genuinely malformed input still errors" {
    const T = struct { a: u32 };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(
        error.UnexpectedEndOfInput,
        parseLenient(T, arena.allocator(),
            \\{"a": 3
        ),
    );
}
