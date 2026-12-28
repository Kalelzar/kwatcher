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

/// Expiration (ms) for advisory.create broadcasts. Null = no broker TTL:
/// an advisory's lifetime is governed by its expiration policy on the
/// hub, not by broker expiry, and a create queued for an absent hub is
/// still worth delivering late.
create_message_expiration: ?u64 = null,

/// Expiration (ms) for advisory.revoke broadcasts.
revoke_message_expiration: ?u64 = null,
