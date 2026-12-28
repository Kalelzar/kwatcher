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

//! A transport that notes what became of the one call made through it, for
//! the call's event record. The engine and any middleware in between don't
//! know it is there.

const std = @import("std");
const transport_mod = @import("transport.zig");
const Transport = transport_mod.Transport;

/// Lives as long as the call. Not for sharing.
pub const ObservedTransport = struct {
    inner: Transport,
    method: ?std.http.Method = null,
    /// The last status received; after a redirect the final one.
    status: ?std.http.Status = null,
    /// What kept a response from arriving. A route's `failed` handler may
    /// have consumed it since.
    err: ?anyerror = null,
    url_buf: [max_url]u8 = undefined,
    url_len: usize = 0,

    /// The rest of a longer URL is cut off.
    const max_url = 512;

    const vtable = Transport.VTable{ .open = open };

    pub fn transport(self: *ObservedTransport) Transport {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn url(self: *const ObservedTransport) []const u8 {
        return self.url_buf[0..self.url_len];
    }

    fn open(ptr: *anyopaque, wire: transport_mod.Wire, allocator: std.mem.Allocator) anyerror!transport_mod.Exchange {
        const self: *ObservedTransport = @ptrCast(@alignCast(ptr));
        self.method = wire.method;
        self.status = null;
        self.err = null;
        self.noteUrl(wire.url, wire.norecord);
        const ex = self.inner.open(wire, allocator) catch |e| {
            self.err = e;
            return e;
        };
        self.status = ex.status;
        return ex;
    }

    /// Without the parts that carry credentials: user info, query and
    /// fragment. A route that opted out of recording keeps its path to
    /// itself as well; some services take their token there.
    fn noteUrl(self: *ObservedTransport, full: []const u8, origin_only: bool) void {
        const scheme_end = if (std.mem.find(u8, full, "://")) |i| i + 3 else 0;
        const rest = full[scheme_end..];
        const authority_end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
        const authority = rest[0..authority_end];
        const host = if (std.mem.findScalarLast(u8, authority, '@')) |i| authority[i + 1 ..] else authority;
        const path = rest[authority_end..];
        self.url_len = 0;
        self.add(full[0..scheme_end]);
        self.add(host);
        if (!origin_only) self.add(path[0 .. std.mem.findAny(u8, path, "?#") orelse path.len]);
    }

    fn add(self: *ObservedTransport, text: []const u8) void {
        const n = @min(text.len, max_url - self.url_len);
        @memcpy(self.url_buf[self.url_len..][0..n], text[0..n]);
        self.url_len += n;
    }
};

test "noteUrl leaves out what may be a credential" {
    var t = ObservedTransport{ .inner = undefined };
    const cases = [_]struct { []const u8, bool, []const u8 }{
        .{ "https://u:p@host.test:8443/a/b?token=1#f", false, "https://host.test:8443/a/b" },
        .{ "http://host.test?token=/x", false, "http://host.test" },
        .{ "http://host.test/bot123/send", true, "http://host.test" },
        .{ "http://host.test/a@b", false, "http://host.test/a@b" },
        .{ "", false, "" },
    };
    for (cases) |c| {
        t.noteUrl(c[0], c[1]);
        try std.testing.expectEqualStrings(c[2], t.url());
    }
    const long: [2000]u8 = @splat('x');
    t.noteUrl("http://host.test/" ++ long, false);
    try std.testing.expectEqual(ObservedTransport.max_url, t.url().len);
}
