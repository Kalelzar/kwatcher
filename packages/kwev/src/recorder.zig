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
const kwev = @import("kwev.zig");

pub const Recorder = struct {
    io: std.Io,
    kwfile: kwev.KWEV,
    writer: std.Io.Writer,
    salt: [32]u8 = undefined,
    /// The link target for the definitions file, owned by the recorder
    /// (the caller's slice may be stack-local).
    header_buf: [64]u8 = undefined,
    header_len: usize = 0,
    /// The directory all files are written to, owned by the recorder.
    dir_buf: [128]u8 = undefined,
    dir_len: usize = 0,
    /// The current file's path including the ".part" suffix it carries
    /// while being written.
    name_buf: [256]u8 = undefined,
    name_len: usize = 0,
    stamp: i64 = 0,
    index: u64 = 0,
    id: u64 = 0,
    max_len: isize = 0,

    const part_suffix = ".part";

    pub fn initPinned(
        self: *Recorder,
        io: std.Io,
        id: u64,
        max_len: isize,
        stamp: i64,
        dir: []const u8,
        link_target: []const u8,
    ) !void {
        self.io = io;
        self.index = 0;
        self.id = id;
        self.max_len = max_len;
        self.stamp = stamp;
        @memcpy(self.dir_buf[0..dir.len], dir);
        self.dir_len = dir.len;
        @memcpy(self.header_buf[0..link_target.len], link_target);
        self.header_len = link_target.len;
        try self.open();
    }

    fn header(self: *const Recorder) []const u8 {
        return self.header_buf[0..self.header_len];
    }

    fn partName(self: *const Recorder) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    fn finalName(self: *const Recorder) []const u8 {
        return self.name_buf[0 .. self.name_len - part_suffix.len];
    }

    fn open(self: *Recorder) !void {
        const file = try std.fmt.bufPrint(
            &self.name_buf,
            "{s}/{d}-thread-{d}.{d}.kwev" ++ part_suffix,
            .{ self.dir_buf[0..self.dir_len], self.stamp, self.id, self.index },
        );
        self.name_len = file.len;
        self.kwfile = try kwev.KWEV.init(self.io, file, self.max_len);
        self.writer = self.kwfile.file.writer();
        // The salt must be fresh per SEV2 chunk (and never all-zero, which
        // crypto random cannot produce in practice).
        self.io.random(&self.salt);
        try kwev.next(&self.writer, self.header(), self.salt);
    }

    pub fn deinit(self: *Recorder) void {
        // The file already ends in a valid end marker after every append;
        // sealing needs no extra write, only trimming the mapping to size
        // and dropping the ".part" staging suffix.
        self.writer.flush() catch {};
        self.kwfile.finalize(self.io, self.writer.end) catch {};
        self.kwfile.deinit(self.io);
        std.Io.Dir.cwd().rename(self.partName(), .cwd(), self.finalName(), self.io) catch |e| {
            std.log.warn("could not rename {s}: {t}", .{ self.partName(), e });
        };
    }

    pub fn rotate(self: *Recorder) !void {
        self.deinit();
        self.index += 1;
        try self.open();
    }

    pub fn append(self: *Recorder, event: anytype) !void {
        kwev.append(&self.writer, self.salt, event) catch |e| {
            // Only a full file is cured by a fresh one; a record too large
            // for its fields would fail there too.
            if (e != error.Full) return e;
            try self.rotate();
            try kwev.append(&self.writer, self.salt, event);
        };
    }
};
