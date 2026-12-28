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

//! Tooling over the KWEV format: inspection, consolidation, dictionary
//! training, trace query and trace graphing — the library behind the `kwev`
//! CLI, callable headlessly (a daemon consolidating "ready" directories uses
//! exactly these entry points).

const std = @import("std");
const metac = @import("kw-core").meta;

pub const Diagnostics = @import("tools/diagnostics.zig").Diagnostics;
pub const parallel = @import("tools/parallel.zig");
pub const archive = @import("tools/archive.zig");
pub const inspection = @import("tools/inspection.zig");
pub const Inspection = inspection.Inspection;
pub const dump = @import("tools/dump.zig");
pub const consolidate = @import("tools/consolidate.zig");
pub const digest = @import("tools/digest.zig");
pub const encrypt = @import("tools/encrypt.zig");
pub const train = @import("tools/train.zig");
pub const query = @import("tools/query.zig");
pub const graph = @import("tools/graph.zig");
pub const render = @import("tools/render.zig");

/// Errors that mean a file's bytes are bad, as opposed to its environment
/// (I/O, permissions, memory, a missing key or link target): reading such a
/// file again can never succeed.
pub fn isContentError(err: anyerror) bool {
    return switch (err) {
        error.NotKWEV,
        error.UnknownChunk,
        error.CRCMismatch,
        error.FileCorrupt,
        error.EndOfStream,
        error.MissingHeader,
        error.UnknownDriver,
        error.UnknownEventType,
        error.UnknownDictionary,
        error.UnknownKey,
        error.UnpairedPayloads,
        error.PayloadCountMismatch,
        error.AuthenticationFailed,
        error.TooManyLinks,
        error.DecompressionFailed,
        error.LengthMismatch,
        error.UnsupportedCompression,
        error.UnexpectedStreamedChunk,
        => true,
        else => false,
    };
}

/// Shared call context for the tools.
///
/// Allocator contract (load-bearing for headless callers): `arena` is NOT
/// thread-safe and must never cross into a pool worker; `gpa` MUST be
/// thread-safe — workers allocate their results from it. Most tools free
/// nothing themselves: a long-lived caller runs each job with a fresh arena
/// and a thread-safe wrapper over it as `gpa` (e.g.
/// `std.heap.ThreadSafeAllocator`), then deinits the arena to reclaim
/// everything, worker results included. The CLI simply lets both live for
/// the process. Exception: `consolidate.run` frees everything it takes from
/// `gpa` before returning, so it can be given a real thread-safe allocator.
pub const Ctx = struct {
    arena: std.mem.Allocator,
    /// Thread-safe allocator for fan-out workers and their results.
    gpa: std.mem.Allocator,
    /// The I/O instance every file operation and fan-out goes through.
    io: std.Io,
    /// Base directory every relative path resolves against (the CLI passes
    /// `std.Io.Dir.cwd()`).
    dir: std.Io.Dir,
    /// Collected human-readable detail for returned errors and warnings.
    diag: *Diagnostics,
};

comptime {
    metac.refAllDeclsRecursive(@This());
}
