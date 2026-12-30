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

//! What kw-asset-hub, its workers and other programs tell each other (schema/asset.dfl). They bring their own routes, so
//! there are only the messages here.
pub const schema = @import("kw-asset-schema").kwatcher.protocol.asset;

pub const Offer = schema.AssetOffer.V1;
pub const Worker = schema.AssetWorker.V1;
pub const Job = schema.AssetJob.V1;
pub const Made = schema.AssetMade.V1;
pub const Tool = schema.Tool;
pub const Piece = schema.Piece;
pub const Task = schema.Task;
pub const Outcome = schema.Outcome;
