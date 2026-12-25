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

//! What an HTTP request's event record says about the request:
//!
//!     .{.type=.HTTP,.method=.GET,.path="/files/7",.query=.{"page"},.body_len=12}
//!
//! `query` has the names of the parameters only. Their values can be
//! credentials (the `code` of a login callback), and so can headers and
//! bodies, which aren't mentioned at all.

const std = @import("std");
const Request = @import("../http.zig").Request;

/// The rest of a longer path is cut off.
const max_path = 1024;
const max_params = 16;
const max_param_name = 64;

pub const Described = struct {
    text: []const u8,
    owner: std.mem.Allocator,

    pub fn deinit(self: Described) void {
        self.owner.free(self.text);
    }
};

pub fn describe(allocator: std.mem.Allocator, req: *const Request) !Described {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    const path = req.url.path;
    try w.print(".{{.type=.HTTP,.method=.{t},.path=\"{f}\"", .{
        req.method,
        std.zig.fmtString(path[0..@min(path.len, max_path)]),
    });
    var params = std.mem.splitScalar(u8, req.url.query, '&');
    var n: usize = 0;
    while (params.next()) |param| {
        // Without a `=` it may be a bare value.
        const end = std.mem.findScalar(u8, param, '=') orelse continue;
        if (end == 0) continue;
        if (n == max_params) break;
        try w.print("{s}\"{f}\"", .{
            if (n == 0) ",.query=.{" else ",",
            std.zig.fmtString(param[0..@min(end, max_param_name)]),
        });
        n += 1;
    }
    if (n != 0) try w.writeAll("}");
    if (req.body_len != 0) try w.print(",.body_len={d}", .{req.body_len});
    try w.writeAll("}");
    return .{ .text = try out.toOwnedSlice(), .owner = allocator };
}

test "describe: names of query parameters, never their values" {
    const httpz = @import("httpz");
    var fixture = httpz.testing.init(.{});
    defer fixture.deinit();
    fixture.req.method = .POST;
    fixture.url("/login/\"cb\"?code=s3cret&state=&s3cret&=s3cret&a%20b=1");
    fixture.body("s3cret");
    const d = try describe(std.testing.allocator, fixture.req);
    defer d.deinit();
    try std.testing.expectEqualStrings(
        ".{.type=.HTTP,.method=.POST,.path=\"/login/\\\"cb\\\"\",.query=.{\"code\",\"state\",\"a%20b\"},.body_len=6}",
        d.text,
    );
}

test "describe: a plain request" {
    const httpz = @import("httpz");
    var fixture = httpz.testing.init(.{});
    defer fixture.deinit();
    fixture.url("/");
    const d = try describe(std.testing.allocator, fixture.req);
    defer d.deinit();
    try std.testing.expectEqualStrings(".{.type=.HTTP,.method=.GET,.path=\"/\"}", d.text);
}

test "describe: long input is cut" {
    const httpz = @import("httpz");
    var fixture = httpz.testing.init(.{});
    defer fixture.deinit();
    const path: [3000]u8 = @splat('/');
    const name: [200]u8 = @splat('Q');
    const more: [40][4]u8 = @splat("&x=1".*);
    fixture.req.url = .{ .path = &path, .query = &(name ++ "=1".* ++ @as([160]u8, @bitCast(more))) };
    const d = try describe(std.testing.allocator, fixture.req);
    defer d.deinit();
    try std.testing.expectEqual(max_path, std.mem.count(u8, d.text, "/"));
    try std.testing.expectEqual(max_param_name, std.mem.count(u8, d.text, "Q"));
    try std.testing.expectEqual(max_params - 1, std.mem.count(u8, d.text, "\"x\""));
}
