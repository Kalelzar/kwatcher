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
const metac = @import("../utils/meta_compat.zig");
const klib = @import("klib");

/// FIXME: Why is this here?
pub fn Keyed(comptime Data: type, comptime key: anytype) type {
    _ = key;
    return struct {
        value: Data,
    };
}

// @deprecated.
pub const InternalArena = klib.mem.InstrumentedArena;

pub const TaggedAllocator = @import("persistent_allocator.zig").TaggedAllocator;
pub const PersistentAllocator = @import("persistent_allocator.zig").PersistentAllocator;
pub const PoolAllocator = @import("pool_allocator.zig").PoolAllocator;
pub const ScopedAllocator = Keyed(std.mem.Allocator, .scoped);

// Ref all decls
comptime {
    metac.refAllDeclsRecursive(@This());
    metac.refAllDeclsRecursive(Keyed(u8, .ref));
}
