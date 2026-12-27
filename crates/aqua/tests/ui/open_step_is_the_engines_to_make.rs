// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The step that speaks is one the engine holds open: nobody speaks as a
//! turn by writing one down.

use prima::{Generation, TurnId};

fn forge(turn: TurnId) -> aqua::OpenStep {
    aqua::OpenStep {
        turn,
        fence: Generation::FIRST,
        seq: 1,
    }
}

fn main() {}
