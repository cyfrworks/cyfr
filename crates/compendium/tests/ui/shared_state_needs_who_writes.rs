// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Nothing is written where others read without the press or the words it is
//! written by.

use compendium::StateKey;
use prima::Revision;
use prima::json::Value;

fn write(frames: &compendium::Frames, tx: &arca::SharedTx<'_, '_>, key: &StateKey) {
    let _ = frames.write(tx, tx.person(), key, &Value::Null, Revision(0));
}

fn main() {}
