// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `invoke.tool`, which a reagent's world has and no manifest can name an
//! operation for yet: every call is refused, and its run says so.

use prima::OpName;
use prima::json::Members;

use super::children::holds_one;
use super::{Of, denied, unread};
use crate::Opus;
use crate::locus::calls::{Tool, read_tool_call};
use crate::locus::host::Answer;

impl Opus {
    pub(super) async fn tool_call(&self, of: Of, args: &Members) -> Answer {
        let Some(Tool { name, action, args }) = read_tool_call(args) else {
            return unread();
        };
        let Some(name) = OpName::parse(&format!("{name}.{action}")) else {
            return Answer::guest("invalid_argument", "There is no operation with that name.");
        };
        if args.as_object().is_none() {
            let message = "Give an operation its arguments by name.";
            return Answer::guest("invalid_argument", message);
        }
        self.answered(move |tx| {
            let live = of.live(tx, false)?;
            if live.holder {
                return Ok(holds_one());
            }
            denied(&live, "tool_undeclared")?;
            let message = format!("The manifest doesn't name {name}.");
            Ok(Answer::guest("tool_denied", &message))
        })
        .await
    }
}
