// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `contracts/generated/mcp/<family>.json`: the tools an agent is offered.

use serde_json::{Value, json};

use crate::emit::{case_schema, json_comment, json_text, object_schema};
use crate::model::Family;

pub fn fragment(family: &Family) -> String {
    let tools: Vec<Value> = family
        .operations
        .iter()
        .filter(|op| op.mcp)
        .map(|op| {
            let answers: Vec<Value> = op
                .answers
                .iter()
                .map(|answer| case_schema(family, answer))
                .collect();
            json!({
                "name": op.name,
                "title": op.words.title,
                "description": op.summary,
                "inputSchema": object_schema(family, &op.args),
                "outputSchema": { "type": "object", "oneOf": answers },
                "annotations": {
                    "readOnlyHint": op.effect == "read",
                    "destructiveHint": op.effect == "destructive",
                    "idempotentHint": op.replay == "safe",
                    "openWorldHint": op.effect == "external",
                }
            })
        })
        .collect();
    json_text(&json!({
        "$comment": json_comment(family, "The tools an agent is offered."),
        "family": family.name,
        "tools": tools,
    }))
}
