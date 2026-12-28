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

/// The driver name in the header of the KWRC recordings these ops fill.
pub const driver_name = "amqp";

/// The amqp ops of a KWRC recording; the record layouts are in
/// kw-core's `src/utils/KWRC.md`. Append only: an op's number is its
/// position. The durable cache writes `open_channel` to `publish`; the rest
/// are KWSPEC's test client's (`client/test_client.zig`): `ack` goes both
/// ways (the SUT's consumer acks; the harness's answers), `nack` to the
/// harness, and `deliver`, `return` and `error` come from it.
pub const Ops = enum {
    unknown,
    open_channel,
    close_channel,
    declare_ephemeral_queue,
    declare_durable_queue,
    bind,
    unbind,
    publish,
    ack,
    nack,
    deliver,
    @"return",
    @"error",
};
