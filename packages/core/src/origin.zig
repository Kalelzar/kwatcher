// This file is part of the kwatcher project.
// Copyright (C) 2025-2026 Borislav Atanasov
// SPDX-License-Identifier: GPL-3.0-only

/// Who a message comes from: an id that no other process has, and that stays
/// the same for as long as this one runs. An id which a registry assigns is
/// neither (it may change, or be handed out again after a restart), so it
/// can't be this. Drivers stamp it on what they send, to know their own
/// messages when those come back (kw-amqp: its dead letters).
///
/// Optional static dependency: a driver makes one up without it.
pub const Origin = struct {
    /// Lives as long as the process' dependencies do.
    id: []const u8,
};
