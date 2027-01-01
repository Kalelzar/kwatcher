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

//! Which provider lets one in here: the OAuth 2.0 Protected Resource Metadata
//! (RFC 9728). A client that knows nothing but the address of the routes asks
//! them without a token, is told in the refusal where this document is, and
//! finds the provider in it. MCP clients sign in this way.
//!
//! ```zig
//! const routes = auth.WithAuth(http.From(Secured, Ctx), .{}) ++ auth.resourceRoutes("/kwev", Ctx, .{});
//! ```
//!
//! with the public address of the same path in `Settings.resource`.

const std = @import("std");
const http = @import("kw-http");

const Settings = @import("settings.zig").Settings;

const well_known = "/.well-known/oauth-protected-resource";
const provider_suffix = "/.well-known/openid-configuration";

pub const Opts = struct {
    /// What a client is to ask the provider for. Without any, some ask for all
    /// that the provider has, which it then refuses.
    scopes: []const []const u8 = &.{"openid"},
};

pub const Document = struct {
    resource: []const u8,
    authorization_servers: []const []const u8,
    scopes_supported: []const []const u8,
    bearer_methods_supported: []const []const u8 = &.{"header"},
};

/// The document about the routes below `path` ("/" for all of them), open to everybody.
pub fn resourceRoutes(comptime path: []const u8, comptime Context: type, comptime opts: Opts) []const type {
    const below = comptime std.mem.trimEnd(u8, path, "/");
    const Handler = struct {
        fn serve(ctx: struct { request: *http.Request, response: *http.Response }, settings: *Settings) !Document {
            _ = ctx.request;
            const resource = settings.resource orelse return error.NotFound;
            return .{
                .resource = resource,
                .authorization_servers = try ctx.response.arena.dupe([]const u8, &.{try issuerOf(settings.well_known)}),
                .scopes_supported = opts.scopes,
            };
        }
    };
    const parser: http.RouteParser(Context) = .{ .routes = &.{} };
    return parser.parseAs(std.fmt.comptimePrint("GET {s}{s} @oauthResource", .{ well_known, below }), Handler.serve).routes;
}

/// The provider's name for itself, which OpenID Connect Discovery puts before the address of its document.
fn issuerOf(provider: []const u8) error{NotADiscoveryDocument}![]const u8 {
    if (!std.mem.endsWith(u8, provider, provider_suffix)) return error.NotADiscoveryDocument;
    return provider[0 .. provider.len - provider_suffix.len];
}

/// Where the document about `resource` is: its path goes behind the well-known one.
pub fn metadataUrl(arena: std.mem.Allocator, resource: []const u8) ![]const u8 {
    const start = (std.mem.find(u8, resource, "://") orelse return error.InvalidResource) + 3;
    const slash = std.mem.findScalarPos(u8, resource, start, '/') orelse resource.len;
    return std.fmt.allocPrint(arena, "{s}" ++ well_known ++ "{s}", .{ resource[0..slash], std.mem.trimEnd(u8, resource[slash..], "/") });
}

/// Whether `resource` can be one: an address with nothing behind its path, which goes into a header as it is.
pub fn validResource(resource: []const u8) bool {
    const rest = for ([_][]const u8{ "https://", "http://" }) |scheme| {
        if (std.mem.startsWith(u8, resource, scheme)) break resource[scheme.len..];
    } else return false;
    if (rest.len == 0 or rest[0] == '/') return false;
    for (rest) |c| if (!std.ascii.isPrint(c) or std.mem.findScalar(u8, " \"\\?#", c) != null) return false;
    return true;
}

comptime {
    std.testing.refAllDecls(@This());
}

test metadataUrl {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "https://mcp.example.com/kwev", "https://mcp.example.com/.well-known/oauth-protected-resource/kwev" },
        .{ "https://mcp.example.com/a/b/", "https://mcp.example.com/.well-known/oauth-protected-resource/a/b" },
        .{ "https://mcp.example.com/", "https://mcp.example.com/.well-known/oauth-protected-resource" },
        .{ "http://127.0.0.1:2020", "http://127.0.0.1:2020/.well-known/oauth-protected-resource" },
    }) |c| try std.testing.expectEqualStrings(c[1], try metadataUrl(arena.allocator(), c[0]));
    try std.testing.expectError(error.InvalidResource, metadataUrl(arena.allocator(), "mcp.example.com"));
}

test validResource {
    for ([_][]const u8{ "https://mcp.example.com/kwev", "http://127.0.0.1:2020", "https://x/" }) |good| try std.testing.expect(validResource(good));
    for ([_][]const u8{ "", "mcp.example.com/kwev", "https://", "https:///kwev", "ftp://x", "https://x/a?b=c", "https://x/#a", "https://x/\"", "https://x/a b", "https://x/\r\nSet-Cookie: a" }) |bad| try std.testing.expect(!validResource(bad));
}

test issuerOf {
    try std.testing.expectEqualStrings("https://idp/realms/r", try issuerOf("https://idp/realms/r" ++ provider_suffix));
    try std.testing.expectError(error.NotADiscoveryDocument, issuerOf("https://idp/realms/r"));
}
