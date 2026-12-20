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

//! `kwev train` — train a zstd dictionary from every event record in the
//! inputs and write it to a standalone kwev file (HDRA + DICT + EOF!) meant
//! to be shared via LINK chunks (`consolidate --dict=<this file>`).

const std = @import("std");
const metac = @import("kw-core").meta;

const kwev = @import("../kwev.zig");
const tools = @import("../tools.zig");

const archive = @import("archive.zig");
const inspection = @import("inspection.zig");

pub const Options = struct {
    dict_id: u16 = 1,
    dict_version: u16 = 1,
    max_size: usize = 112640,
};

pub const Result = struct {
    files: usize,
    samples: usize,
    corpus_bytes: usize,
    dict_bytes: usize,
};

pub fn run(
    ctx: tools.Ctx,
    output: []const u8,
    inputs: []const []const u8,
    opts: Options,
) !Result {
    if (opts.dict_id == 0 or opts.dict_version == 0) {
        try ctx.diag.err("dictionary id and version must be non-zero (0 is reserved)", .{});
        return error.ReservedDictionaryId;
    }

    const files = try archive.collectInputs(ctx.arena, ctx.io, ctx.dir, inputs, ctx.diag);

    // Samples are the per-event wire bytes of an EVN2 event (header + data +
    // properties), mirroring the byte stream EVNC compresses.
    var samples = std.ArrayList([]const u8).empty;
    var corpus_bytes: usize = 0;
    var header: ?kwev.structures.HeaderA = null;
    for (files) |path| {
        const insp = try inspection.loadValidated(ctx, path);
        if (header == null) header = insp.header;
        for (insp.batches.items) |b| {
            for (b.records) |r| {
                const sample = try ctx.arena.alloc(u8, 10 + r.data.len + r.properties.len);
                std.mem.writeInt(u16, sample[0..2], r.event_id, .big);
                std.mem.writeInt(u32, sample[2..6], try kwev.Writer.field(u32, r.data.len), .big);
                std.mem.writeInt(u32, sample[6..10], try kwev.Writer.field(u32, r.properties.len), .big);
                @memcpy(sample[10..][0..r.data.len], r.data);
                @memcpy(sample[10 + r.data.len ..], r.properties);
                try samples.append(ctx.arena, sample);
                corpus_bytes += sample.len;
            }
        }
    }
    if (samples.items.len == 0) {
        try ctx.diag.err("no event records in the inputs", .{});
        return error.NoSamples;
    }

    const dict = try kwev.compress.trainDict(ctx.arena, samples.items, opts.max_size);

    const chunks = [_]kwev.structures.ChunkData{
        .{ .header_a = header.? },
        .{ .dict = .{
            .id = opts.dict_id,
            .version = opts.dict_version,
            .algorithm = .zstd,
            .dictionary = dict,
        } },
    };
    _ = try archive.writeArchive(ctx.arena, ctx.io, ctx.dir, output, &chunks, dict.len + 4096);

    return .{
        .files = files.len,
        .samples = samples.items.len,
        .corpus_bytes = corpus_bytes,
        .dict_bytes = dict.len,
    };
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
