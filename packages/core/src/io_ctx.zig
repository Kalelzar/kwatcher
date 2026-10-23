// This file is part of the kwatcher project.
//
// Copyright (C) 2026 Borislav Atanasov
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

//! Dependency-hub providers for the process-wide `std.Io` instance and the
//! environment map. Both are owned by `main` (`std.process.Init`) and handed to
//! the server, which registers these at `.all` so drivers get them as `init`
//! parameters and route handlers can `require(std.Io)` /
//! `require(*const std.process.Environ.Map)` -- the same way the allocator is
//! threaded today.
const std = @import("std");

pub const IoCtx = struct {
    io: std.Io,

    pub fn ioFac(self: *@This()) std.Io {
        return self.io;
    }
};

pub const EnvCtx = struct {
    environ: *const std.process.Environ.Map,

    pub fn environFac(self: *@This()) *const std.process.Environ.Map {
        return self.environ;
    }
};
