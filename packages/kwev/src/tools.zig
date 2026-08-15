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

pub const Diagnostics = @import("tools/diagnostics.zig").Diagnostics;
pub const parallel = @import("tools/parallel.zig");
pub const archive = @import("tools/archive.zig");
pub const inspection = @import("tools/inspection.zig");
pub const Inspection = inspection.Inspection;
pub const dump = @import("tools/dump.zig");
pub const consolidate = @import("tools/consolidate.zig");
pub const train = @import("tools/train.zig");
pub const query = @import("tools/query.zig");
pub const graph = @import("tools/graph.zig");
pub const render = @import("tools/render.zig");

/// Shared call context for the tools.
///
/// Allocator contract (load-bearing for headless callers): `arena` is NOT
/// thread-safe and must never cross into a pool worker; `gpa` MUST be
/// thread-safe — workers allocate their results from it. The tools free
/// nothing themselves: a long-lived caller runs each job with a fresh arena
/// and a thread-safe wrapper over it as `gpa` (e.g.
/// `std.heap.ThreadSafeAllocator`), then deinits the arena to reclaim
/// everything, worker results included. The CLI simply lets both live for
/// the process.
pub const Ctx = struct {
    arena: std.mem.Allocator,
    /// Thread-safe allocator for pool workers and their results.
    gpa: std.mem.Allocator,
    /// Base directory every relative path resolves against (the CLI passes
    /// `std.fs.cwd()`).
    dir: std.fs.Dir,
    /// Shared thread pool; null fans out on a transient per-call pool.
    pool: ?*std.Thread.Pool = null,
    /// Collected human-readable detail for returned errors and warnings.
    diag: *Diagnostics,
};

comptime {
    std.testing.refAllDeclsRecursive(@This());
}
