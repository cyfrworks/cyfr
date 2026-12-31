// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Memory as `cyfrd` sees it: records come in, and its person finds what
//! was learned from them.

#[path = "aqua_memory/capture.rs"]
mod capture;
#[path = "aqua_memory/conformance.rs"]
mod conformance;
#[path = "aqua_memory/publish.rs"]
mod publish;
#[path = "aqua_memory/purge.rs"]
mod purge;
#[path = "aqua_memory/recall.rs"]
mod recall;
#[path = "aqua_memory/support.rs"]
mod support;
