// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The operations a run asks for, which no manifest can name.

use super::children::guest;
use super::*;

const CALLER: &str = "r:local.caller";

#[tokio::test]
async fn an_operation_no_manifest_names_is_not_called_and_the_run_says_so() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    home.holds_reagent("caller", json!({})).await;
    let (run, _, mut runner) = attached(&home, &mut worker, CALLER, "api#go").await;
    let uses = json!({ "action": "call", "args": {}, "name": "toolserver" }).to_string();
    let mut kind = async |args: String| guest(runner.call(Callback::ToolCall, &args).await);
    for (from, to) in [("toolserver", "toolserver"), ("toolserver", "file")] {
        assert_eq!(kind(uses.replace(from, to)).await, "tool_denied");
    }
    let said = vec![value(r#"{"denied":"tool_undeclared"}"#); 2];
    assert_eq!(home.events(run).await, said);
    // What is no operation, or has no arguments, is refused as that.
    for (from, to) in [
        ("toolserver", "Tool Server"),
        ("\"call\"", "\"call.now\""),
        ("{}", "[]"),
    ] {
        assert_eq!(
            kind(uses.replace(from, to)).await,
            "invalid_argument",
            "{to}"
        );
    }
    assert_eq!(home.events(run).await, said);
}
