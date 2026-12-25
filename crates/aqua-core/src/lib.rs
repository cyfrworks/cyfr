// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn does next, decided from where it is and what happened.
//!
//! `step` is total and always answers the same: it reads no clock, draws
//! nothing at random and touches nothing. Whoever calls it commits what it
//! decides and then does it.
#![forbid(unsafe_code)]
#![expect(
    unused_variables,
    reason = "a signature whose body is `todo!()` uses none of them"
)]

mod capture;
mod turn;

pub use capture::{CapturedMessage, CapturedTurn, MessageKind};
/// Whose rows something is in: a person's athanor or a shared thread.
pub use prima::ScopeId as Scope;
pub use prima::flow::Widening;
pub use turn::{
    BrainEnd, BrainRequest, CallId, CardSpec, Decision, Delta, EndReason, FrameTarget, HeldWrite,
    Message, NewMessage, OwnThreadKind, PendingCall, Phase, ScheduleNote, Settlement, StateKey,
    StepRecord, StopReason, TimerId, ToolCall, ToolList, ToolOutcome, Transcript, TurnBudget,
    TurnEvent, TurnState, WaitFor, step,
};
