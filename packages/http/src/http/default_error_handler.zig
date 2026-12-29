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
const Response = @import("../http.zig").Response;
const Request = @import("../http.zig").Request;
const Result = @import("./response.zig");

fn makeResult(
    e: anyerror,
    comptime title: []const u8,
    comptime status: u10,
    res: *Response,
    io: std.Io,
) void {
    const stat = comptime Result.toStatus(status);
    const R = Result.Json(void, .{status});
    const I = @FieldType(R, "value");
    const i = @unionInit(I, @tagName(stat), .{
        .type = e,
        .title = title,
        .details = "TODO",
        .instance = "TODO",
    });
    const r = R{ .value = i };
    res.status = 404;
    r.write(io, res.writer(), res) catch {
        res.written = true;
    };
}

pub const DefaultErrorHandler = struct {
    pub fn preQueue(io: std.Io, e: anyerror, req: *Request, res: *Response) void {
        _ = req;
        if (res.written) return;
        switch (e) {
            error.NotFound, error.FileNotFound => |fe| makeResult(
                fe,
                "Not Found",
                404,
                res,
                io,
            ),
            error.MethodNotAllowed => |fe| makeResult(
                fe,
                "Method not allowed",
                405,
                res,
                io,
            ),
            error.QueueFull => |fe| makeResult(
                fe,
                "Service is unavailable",
                503,
                res,
                io,
            ),
            else => makeResult(
                e,
                "Unexpected Error",
                500,
                res,
                io,
            ),
        }
    }

    pub fn postQueue(io: std.Io, e: anyerror, req: *Request, res: *Response) ?anyerror {
        _ = req;
        if (res.written) return e;
        switch (e) {
            error.NotFound, error.FileNotFound => |fe| makeResult(
                fe,
                "Not Found",
                404,
                res,
                io,
            ),
            error.Unauthorized => |fe| makeResult(
                fe,
                "Unauthorized",
                401,
                res,
                io,
            ),
            error.Forbidden => |fe| makeResult(
                fe,
                "Forbidden",
                403,
                res,
                io,
            ),
            error.InvalidBody, error.NoBody => |fe| makeResult(
                fe,
                "The body can't be read",
                400,
                res,
                io,
            ),
            error.BodyTooBig => |fe| makeResult(
                fe,
                "Request body is too large",
                413,
                res,
                io,
            ),
            else => |fe| {
                makeResult(
                    fe,
                    "Unexpected Error",
                    500,
                    res,
                    io,
                );
                return fe;
            },
        }
        return null;
    }
};

// Ref all decls
comptime {
    _ = &DefaultErrorHandler.preQueue;
    _ = &DefaultErrorHandler.postQueue;
}
