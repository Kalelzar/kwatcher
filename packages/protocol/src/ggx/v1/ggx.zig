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

//! What kw-ggx, kw-ggx-planner, kw-ggx-search and kw-ggx-worker tell each other (schema/ggx.dfl). They bring their own
//! routes, so there are only messages here.
const std = @import("std");
const core = @import("kw-core");

pub const schema = @import("kw-ggx-schema").kwatcher.protocol.ggx;

pub const Batch = Json(schema.GgxBatch.V1);
pub const Scores = Json(schema.GgxScores.V1);
pub const Blob = Json(schema.GgxBlob.V1);
pub const Question = Json(schema.GgxQuestion.V1);
pub const Answer = Json(schema.GgxAnswer.V1);
pub const Climb = Json(schema.GgxClimb.V1);
pub const Climbed = Json(schema.GgxClimbed.V1);
pub const RollCall = Json(schema.GgxRollCall.V1);
pub const Present = Json(schema.GgxPresent.V1);

pub const Status = schema.Status;
pub const Outcome = schema.Outcome;
pub const Kind = schema.Kind;
pub const News = schema.News;
pub const Why = schema.Why;
pub const Rung = schema.Rung;
pub const Team = schema.Team;
pub const Raise = schema.Raise;
pub const Upgrade = schema.Upgrade;
pub const Price = schema.Price;
pub const Fit = schema.Fit;
pub const ModuleStats = schema.ModuleStats;
pub const Link = schema.Link;
pub const Goal = schema.Goal;

/// A schema version as the ggx programs send and read it: the fields of its model, with their defaults.
///
/// Not the version itself, for two reasons. Its `jsonParse` refuses a message that leaves out a field with a default.
/// And kw-amqp sends whatever can be packed as ZPack, which programs built before schema/ggx.dfl can't read.
fn Json(comptime Version: type) type {
    const Model = @typeInfo(@TypeOf(Version.toModel)).@"fn".return_type.?;
    const version: Version = undefined;
    const Message = core.schema.Schema(version.schema_version, version.schema_name, Model);
    // zettel.lock holds the version's fields, so these have to be the same.
    const locked = @typeInfo(Version).@"struct";
    const sent = @typeInfo(Message).@"struct";
    if (locked.field_names.len != sent.field_names.len) @compileError(version.schema_name ++ " lacks a field of its model");
    for (locked.field_names, locked.field_types, sent.field_names, sent.field_types) |name, T, sent_name, Sent|
        if (!std.mem.eql(u8, name, sent_name) or T != Sent) @compileError(version.schema_name ++ " and its model differ at " ++ name);
    return Message;
}

test {
    _ = @import("test.zig");
}
