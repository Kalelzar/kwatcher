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
const windows = std.os.windows;

// `std.os.windows` binds the `Nt*` section calls and the `SECTION_*` constants
// but not the kernel32 file-mapping API, which is the far smaller surface for
// what we need. kernel32 is always linked for Windows targets, so these
// resolve without any extra build wiring.
extern "kernel32" fn CreateFileMappingW(
    hFile: windows.HANDLE,
    lpFileMappingAttributes: ?*windows.SECURITY_ATTRIBUTES,
    flProtect: windows.DWORD,
    dwMaximumSizeHigh: windows.DWORD,
    dwMaximumSizeLow: windows.DWORD,
    lpName: ?windows.LPCWSTR,
) callconv(.winapi) ?windows.HANDLE;

extern "kernel32" fn MapViewOfFile(
    hFileMappingObject: windows.HANDLE,
    dwDesiredAccess: windows.DWORD,
    dwFileOffsetHigh: windows.DWORD,
    dwFileOffsetLow: windows.DWORD,
    dwNumberOfBytesToMap: windows.SIZE_T,
) callconv(.winapi) ?windows.LPVOID;

extern "kernel32" fn UnmapViewOfFile(
    lpBaseAddress: windows.LPCVOID,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn FlushViewOfFile(
    lpBaseAddress: windows.LPCVOID,
    dwNumberOfBytesToFlush: windows.SIZE_T,
) callconv(.winapi) windows.BOOL;

const FILE_MAP_WRITE: windows.DWORD = 0x0002;
const FILE_MAP_READ: windows.DWORD = 0x0004;

/// Windows counterpart of the linux `mmap`-backed recorder file. The lifecycle
/// the callers rely on (`recorder.zig`, `runtime`'s definitions file) is
/// always `writer().flush()` -> `truncate(len)` -> `deinit(sync)` -> `rename`,
/// which is what lets the deferred truncate below work.
pub const MappedFile = struct {
    file: std.Io.File,
    /// The section object backing `mapping`. Must outlive the view and be
    /// closed after it is unmapped.
    section: windows.HANDLE,
    mapping: []align(std.heap.page_size_min) u8,
    /// Recorded by `truncate`, applied by `deinit`. See `truncate`.
    final_size: ?usize = null,

    pub fn init(io: std.Io, rel: []const u8, flen: isize) !MappedFile {
        // Same flags as the linux implementation: the recorder re-opens its
        // own files and the caller renames them out from under the lock once
        // closed. Windows takes the lock as a byte-range `LockFileEx` with
        // FILE_SHARE_* left open, so it does not obstruct that rename.
        const file = try std.Io.Dir.cwd().createFile(io, rel, .{
            .exclusive = false,
            .lock = .exclusive,
            .read = true,
        });
        errdefer file.close(io);

        const len: u64 = @intCast(flen);

        // Creating a section larger than the file grows the file to match.
        // That is this platform's equivalent of the linux `fallocate`
        // preallocation — the whole window is backed before the first write.
        const section = CreateFileMappingW(
            file.handle,
            null,
            @bitCast(windows.PAGE{ .READWRITE = true }),
            @truncate(len >> 32),
            @truncate(len & 0xffff_ffff),
            null,
        ) orelse return windows.unexpectedError(windows.GetLastError());
        errdefer windows.CloseHandle(section);

        const view = MapViewOfFile(
            section,
            FILE_MAP_READ | FILE_MAP_WRITE,
            0,
            0,
            @intCast(len),
        ) orelse return windows.unexpectedError(windows.GetLastError());

        // Views are aligned to the allocation granularity (64 KiB), which is
        // a stricter guarantee than the page alignment the slice type claims.
        const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(view));

        return .{
            .file = file,
            .section = section,
            .mapping = ptr[0..@intCast(len)],
        };
    }

    /// Record the file's final size; it is applied by `deinit` once the view
    /// is gone.
    ///
    /// Unlike the linux implementation this does NOT take effect immediately:
    /// Windows refuses to resize a file while a view of it is mapped
    /// (`STATUS_USER_MAPPED_FILE`, surfaced as `error.AccessDenied`), so the
    /// resize has to happen after the unmap. Every current caller truncates
    /// only as the last act before `deinit`, so the two platforms are
    /// indistinguishable in practice — but a caller that truncated and then
    /// kept reading through `mapping` would see the untruncated window here.
    pub fn truncate(self: *MappedFile, io: std.Io, final_size: usize) !void {
        _ = io;
        self.final_size = final_size;
    }

    /// Ordering is load-bearing: the view must be unmapped and the section
    /// closed before the file can be resized, and the file handle must be
    /// closed before callers can rename the result.
    pub fn deinit(self: *MappedFile, io: std.Io, should_sync: bool) void {
        if (should_sync) _ = FlushViewOfFile(self.mapping.ptr, self.mapping.len);
        _ = UnmapViewOfFile(self.mapping.ptr);
        windows.CloseHandle(self.section);
        if (self.final_size) |size| self.file.setLength(io, size) catch {};
        self.file.close(io);
    }

    pub fn writer(self: *MappedFile) std.Io.Writer {
        return .{
            .buffer = self.mapping,
            .vtable = &.{
                .drain = std.Io.Writer.fixedDrain,
                .rebase = std.Io.Writer.failingRebase,
                .flush = flushView,
            },
        };
    }

    pub fn reader(self: *MappedFile) std.Io.Reader {
        return std.Io.Reader.fixed(self.mapping);
    }

    pub fn limitReader(self: *MappedFile, offset: usize, length: usize) std.Io.Reader {
        std.debug.assert(offset + length <= self.mapping.len);
        return std.Io.Reader.fixed(self.mapping[offset .. offset + length]);
    }
};

/// The linux counterpart `msync`s the same way: the buffer the writer holds is
/// the whole mapping, and flushing a view needs nothing but its address and
/// length, so no access to the `MappedFile` itself is required here.
fn flushView(w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (FlushViewOfFile(w.buffer.ptr, w.buffer.len) == .FALSE) return error.WriteFailed;
}
