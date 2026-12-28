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

//! File and chunk IO shared by every kwev tool. All paths resolve against a
//! caller-provided base directory so a headless caller is not tied to the
//! process cwd.

const std = @import("std");
const metac = @import("kw-core").meta;

const kwev = @import("../kwev.zig");

const Diagnostics = @import("diagnostics.zig").Diagnostics;

pub fn readChunks(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
) ![]const kwev.structures.ChunkData {
    // No size cap: consolidated archives grow without bound. Callers that
    // must not hold a whole file use `readChunksStreaming`.
    const data = try dir.readFileAlloc(io, path, allocator, .unlimited);
    var fixed = std.Io.Reader.fixed(data);
    var reader = kwev.Reader{ .reader = &fixed };
    return reader.readAll(allocator);
}

/// `readChunks` without loading the file whole: the chunks are read through
/// a small buffer and copied into `allocator`. With `skip_events`, event
/// payloads are dropped (CRC-checked, not kept) — a definitions-only read.
pub fn readChunksStreaming(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    skip_events: bool,
) ![]const kwev.structures.ChunkData {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var fr = file.reader(io, &buf);
    var reader = kwev.StreamingReader{ .reader = &fr.interface, .skip_events = skip_events };
    return reader.readAll(allocator) catch |e| switch (e) {
        error.ReadFailed => fr.err orelse e,
        else => e,
    };
}

/// Streams an archive into `<output>.part` and renames it into place on
/// `finish`, so the output name only ever holds a complete file. `abort`
/// (also safe after `finish`) removes the partial file.
pub const ArchiveWriter = struct {
    io: std.Io,
    dir: std.Io.Dir,
    output: []const u8,
    part: []const u8,
    file: ?std.Io.File,
    file_writer: std.Io.File.Writer,
    writer: kwev.StreamingWriter,

    /// `buffer` backs the file writer and must outlive this.
    pub fn create(
        self: *ArchiveWriter,
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        output: []const u8,
        buffer: []u8,
    ) !void {
        const part = try allocator.print("{s}.part", .{output});
        const file = try dir.createFile(io, part, .{});
        self.* = .{
            .io = io,
            .dir = dir,
            .output = output,
            .part = part,
            .file = file,
            .file_writer = file.writer(io, buffer),
            .writer = undefined,
        };
        self.writer = .{ .writer = &self.file_writer.interface };
    }

    /// Flush to the disk, close and rename into place. Returns the archive size.
    pub fn finish(self: *ArchiveWriter) !u64 {
        self.file_writer.interface.flush() catch |e| return self.file_writer.err orelse e;
        const file = self.file.?;
        // A caller may delete its inputs once this returns.
        try file.sync(self.io);
        self.file = null;
        file.close(self.io);
        try self.dir.rename(self.part, self.dir, self.output, self.io);
        return self.writer.pos;
    }

    pub fn abort(self: *ArchiveWriter) void {
        const file = self.file orelse return;
        self.file = null;
        file.close(self.io);
        self.dir.deleteFile(self.io, self.part) catch {};
    }
};

/// A .rel link target resolves relative to the linking file, per spec.
pub fn resolveRelative(allocator: std.mem.Allocator, base_file: []const u8, rel: []const u8) ![]const u8 {
    const dir = std.fs.path.dirname(base_file) orelse "";
    return if (dir.len == 0) rel else try std.fs.path.join(allocator, &.{ dir, rel });
}

/// Stage as .part and rename so the output name only ever holds a complete
/// file.
pub fn writeAtomic(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    output: []const u8,
    data: []const u8,
) !void {
    const part = try allocator.print("{s}.part", .{output});
    try dir.writeFile(io, .{ .sub_path = part, .data = data });
    try dir.rename(part, dir, output, io);
}

/// Serialize chunks into a `capacity`-byte buffer and atomically write the
/// result to `output`. Returns the serialized size.
pub fn writeArchive(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    output: []const u8,
    chunks: []const kwev.structures.ChunkData,
    capacity: usize,
) !usize {
    const buf = try allocator.alloc(u8, capacity);
    var w = std.Io.Writer.fixed(buf);
    var writer = kwev.Writer{ .writer = &w };
    const size = try writer.writeAll(chunks);
    try writeAtomic(allocator, io, dir, output, buf[0..size]);
    return size;
}

/// Expand files/directories into a flat input list. Directories are scanned
/// (non-recursively) for .kwev/.kwev.part files, sorted by name (run stamps
/// are fixed-width milliseconds, so name order = run order). Inputs are not
/// deduplicated.
///
/// Daemon caveat: `writeAtomic` stages `<output>.part`, which this filter
/// would pick up — consolidate into a different directory than the one being
/// scanned, or tolerate the transient window.
pub fn collectInputs(
    allocator: std.mem.Allocator,
    io: std.Io,
    base: std.Io.Dir,
    inputs: []const []const u8,
    diag: *Diagnostics,
) ![]const []const u8 {
    var files = std.ArrayList([]const u8).empty;
    for (inputs) |input| {
        if (base.openDir(io, input, .{ .iterate = true })) |d| {
            var dir = d;
            defer dir.close(io);
            var names = std.ArrayList([]const u8).empty;
            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                if (entry.kind != .file) continue;
                if (!std.mem.endsWith(u8, entry.name, ".kwev") and
                    !std.mem.endsWith(u8, entry.name, ".kwev.part")) continue;
                try names.append(allocator, try std.fs.path.join(allocator, &.{ input, entry.name }));
            }
            std.mem.sort([]const u8, names.items, {}, stringLessThan);
            try files.appendSlice(allocator, names.items);
        } else |_| {
            try files.append(allocator, input);
        }
    }
    if (files.items.len == 0) {
        try diag.err("no input files", .{});
        return error.NoInputs;
    }
    return files.items;
}

fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "collectInputs expands directories sorted and filtered" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.kwev", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.kwev", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c.kwev.part", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "noise.txt", .data = "" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag = Diagnostics.init(arena.allocator());

    const files = try collectInputs(arena.allocator(), std.testing.io, tmp.dir, &.{"."}, &diag);
    try std.testing.expectEqual(@as(usize, 3), files.len);
    try std.testing.expectEqualStrings("./a.kwev", files[0]);
    try std.testing.expectEqualStrings("./b.kwev", files[1]);
    try std.testing.expectEqualStrings("./c.kwev.part", files[2]);

    // Plain file arguments pass through untouched, even nonexistent ones.
    const passthrough = try collectInputs(arena.allocator(), std.testing.io, tmp.dir, &.{"missing.kwev"}, &diag);
    try std.testing.expectEqual(@as(usize, 1), passthrough.len);
    try std.testing.expectEqualStrings("missing.kwev", passthrough[0]);
}

test "collectInputs reports empty input sets" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "noise.txt", .data = "" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag = Diagnostics.init(arena.allocator());

    try std.testing.expectError(error.NoInputs, collectInputs(arena.allocator(), std.testing.io, tmp.dir, &.{"."}, &diag));
    try std.testing.expectEqual(@as(usize, 1), diag.messages.items.len);
    try std.testing.expectEqualStrings("no input files", diag.messages.items[0].text);
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
