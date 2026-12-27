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

//! The messages that move a collected file from kw-kwev-collector to
//! kw-kwev-ingest (`schema/transfer.dfl`): the collector offers a file, ingest
//! answers what to do with it, the collector says when it has uploaded it.
//! Later, whoever reads the files asks every ingest for a `Listing`, and who
//! can't wait asks every collector with a `Collect`.
//! Decoding one, in either encoding, refuses values its schema doesn't allow.
const std = @import("std");
const schema = @import("kw-kwev-schema").kwatcher.kwev.transfer;

const Context = @import("kw-core").schema.Context;

pub const Offer = schema.Kwev.Offer;
pub const Answer = schema.Kwev.Answer;
pub const Uploaded = schema.Kwev.Uploaded;
/// Asks every ingest for what it has stored.
pub const List = schema.Kwev.List;
/// A part of what one ingest has stored.
pub const Listing = schema.Kwev.Listing;
/// A file in a `Listing`.
pub const StoredFile = schema.StoredFile;
/// Asks every collector to hand over now what it has.
pub const Collect = schema.Kwev.Collect;
/// What each of them says about that.
pub const Collected = schema.Kwev.Collected;
/// How far it is.
pub const Progress = schema.Progress;
/// What an `Answer` tells the sender to do.
pub const Decision = schema.Decision;
/// Leave to upload one file once.
pub const Grant = schema.Grant;

/// Whether a string is 64 lowercase hex digits.
pub const isSha256 = schema.sha256P;
/// Whether a string is a service name, which is also safe as a folder name.
pub const isService = schema.serviceP;

const test_digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

test "the messages survive both encodings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx: Context = .{ .allocator = arena.allocator() };
    const digest = test_digest;

    const offer = Offer.V1{ .token = "a.b.c", .service = "kw-ggx", .sha256 = digest, .bytes = 50_427_188, .records = 2_362_781 };
    try std.testing.expectEqualDeep(offer, try Offer.V1.unpackBytes(&ctx, try offer.pack(&ctx)));
    try std.testing.expectEqualDeep(offer, try Offer.V1.fromJson(&ctx, try offer.toJson(&ctx)));

    const uploaded = Uploaded.V1{ .ticket = "t" };
    try std.testing.expectEqualDeep(uploaded, try Uploaded.V1.unpackBytes(&ctx, try uploaded.pack(&ctx)));

    var headers: @FieldType(Grant, "headers") = .{};
    try headers.zaPutInPlace(&ctx, "Content-Type", "application/octet-stream");
    try headers.zaPutInPlace(&ctx, "x-amz-checksum-sha256", "abc=");
    for ([_]Decision{
        .{ .upload = .{
            .ticket = "t",
            .method = "PUT",
            .url = "https://kwev.example/v1/upload/t",
            .headers = headers,
            .send_token = true,
            .expires_at_ms = 1_798_000_000_000,
        } },
        .{ .wait = .{ .seconds = 60 } },
        .{ .stored = .{} },
        .{ .rejected = .{ .reason = "readable payloads" } },
    }) |decision| {
        const answer = Answer.V1{ .service = "kw-ggx", .sha256 = digest, .decision = decision };
        for ([_]Answer.V1{
            try Answer.V1.unpackBytes(&ctx, try answer.pack(&ctx)),
            try Answer.V1.fromJson(&ctx, try answer.toJson(&ctx)),
        }) |back| {
            var got = back;
            if (got.decision == .upload) {
                // A hash map: equal by its entries, not by its memory.
                const entries = try got.decision.upload.headers.zaSortedEntries(&ctx);
                try std.testing.expectEqualDeep(try headers.zaSortedEntries(&ctx), entries);
                got.decision.upload.headers = headers;
            }
            try std.testing.expectEqualDeep(answer, got);
        }
    }
}

/// By every way in and out: `pack`, and both readers of JSON, the second being
/// how kw-amqp decodes a message. `toJson` checks nothing.
fn expectRefused(ctx: *Context, bad: Offer.V1) !void {
    const json = try bad.toJson(ctx);
    try std.testing.expectError(error.RefinementViolated, bad.pack(ctx));
    try std.testing.expectError(error.RefinementViolated, Offer.V1.fromJson(ctx, json));
    try std.testing.expectError(error.UnexpectedToken, std.json.parseFromSliceLeaky(Offer.V1, ctx.allocator, json, .{ .ignore_unknown_fields = true }));
}

test "an offer that names no file or leaves its folder is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx: Context = .{ .allocator = arena.allocator() };
    const good = Offer.V1{ .token = "", .service = "kw-ggx", .sha256 = test_digest, .bytes = 1, .records = 1 };
    _ = try good.pack(&ctx);

    for ([_][]const u8{ "", ".", "..", "../x", "a/b", "a\\b", ".hidden", "a b", test_digest ++ test_digest ++ "x" }) |service| {
        var bad = good;
        bad.service = service;
        try std.testing.expect(!isService(service));
        try expectRefused(&ctx, bad);
    }
    for ([_][]const u8{ "", "abc", "A" ++ test_digest[1..], test_digest ++ "0", "../" ++ test_digest[3..] }) |sha256| {
        var bad = good;
        bad.sha256 = sha256;
        try std.testing.expect(!isSha256(sha256));
        try expectRefused(&ctx, bad);
    }
}

test "a collect and what is reported about it survive both encodings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx: Context = .{ .allocator = arena.allocator() };
    const collect = Collect.V1{ .request = "r1" };
    try std.testing.expectEqualDeep(collect, try Collect.V1.unpackBytes(&ctx, try collect.pack(&ctx)));
    try std.testing.expectEqualDeep(collect, try Collect.V1.fromJson(&ctx, try collect.toJson(&ctx)));
    for ([_]Progress{
        .{ .working = .{} },
        .{ .finished = .{ .stored = 3, .left = 1, .unread = 0 } },
        .{ .unable = .{ .reason = "no key" } },
    }) |progress| {
        const report = Collected.V1{ .request = "r1", .machine = "hz-sky", .progress = progress };
        try std.testing.expectEqualDeep(report, try Collected.V1.unpackBytes(&ctx, try report.pack(&ctx)));
        try std.testing.expectEqualDeep(report, try Collected.V1.fromJson(&ctx, try report.toJson(&ctx)));
    }
}

test "a list and its listing survive both encodings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx: Context = .{ .allocator = arena.allocator() };

    var list = List.V1{ .positions = .{} };
    for ([_]List.V1{ try List.V1.unpackBytes(&ctx, try list.pack(&ctx)), try List.V1.fromJson(&ctx, try list.toJson(&ctx)) }) |back| {
        try std.testing.expectEqual(0, (try back.positions.zaSortedEntries(&ctx)).len);
    }
    try list.positions.zaPutInPlace(&ctx, "pi-envelop", "1798000000.12");
    try list.positions.zaPutInPlace(&ctx, "hz-sky", "");
    for ([_]List.V1{ try List.V1.unpackBytes(&ctx, try list.pack(&ctx)), try List.V1.fromJson(&ctx, try list.toJson(&ctx)) }) |back| {
        try std.testing.expectEqualDeep(try list.positions.zaSortedEntries(&ctx), try back.positions.zaSortedEntries(&ctx));
    }

    const file = StoredFile{
        .machine = "pi-pursuit",
        .service = "kw-ggx",
        .sha256 = test_digest,
        .bytes = 50_427_188,
        .records = 2_362_781,
        .stored_at_ms = 1_798_000_000_000,
        .url = "file:///var/lib/kw-kwev-ingest/store/x.kwev",
    };
    for ([_][]const StoredFile{ &.{}, &.{ file, file } }) |files| {
        const listing = Listing.V1{ .store = "pi-envelop", .after = "", .files = files, .position = "1798000000.12", .more = files.len > 0 };
        try std.testing.expectEqualDeep(listing, try Listing.V1.unpackBytes(&ctx, try listing.pack(&ctx)));
        try std.testing.expectEqualDeep(listing, try Listing.V1.fromJson(&ctx, try listing.toJson(&ctx)));
    }

    // Names are checked inside the list too.
    var bad = file;
    bad.machine = "../x";
    const listing = Listing.V1{ .store = "pi-envelop", .after = "", .files = &.{bad}, .position = "", .more = false };
    try std.testing.expectError(error.RefinementViolated, listing.pack(&ctx));
}
