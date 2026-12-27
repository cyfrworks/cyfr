// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn does next, decided from where it is and what happened.
//!
//! `step` is total and always answers the same: it reads no clock, draws
//! nothing at random and touches nothing. Whoever calls it commits what it
//! decides and then does it.
#![forbid(unsafe_code)]

mod brain;
mod capture;
mod parse;
mod records;
mod turn;

pub use brain::{asked, from_model, heard, to_model};
pub use capture::{CapturedMessage, CapturedTurn, MessageKind};
pub use parse::{
    MAX_ARGS_BYTES, MAX_CALL_ID_BYTES, MAX_CARD_ACTS, MAX_CARD_BYTES, MAX_STATE_BYTES, PLACE_CARD,
    Parsed, SAY_ALOUD, WRITE_FRAME_STATE, parse, tools,
};
/// Whose rows something is in: a person's athanor or a shared thread.
pub use prima::ScopeId as Scope;
pub use prima::flow::Widening;
pub use records::{MESSAGE_POSTED, MessagePosted, TURN_ENDED, TurnEnded};
pub use turn::{
    BrainEnd, BrainRequest, CallId, CardSpec, Decision, Delta, EndReason, FrameTarget, HeldWrite,
    MAX_MESSAGE_CHARS, MAX_RESULT_BYTES, Message, NewMessage, OwnThreadKind, PendingCall, Phase,
    Place, ScheduleNote, Settlement, StateKey, StepRecord, StopReason, TimerId, ToolCall, ToolList,
    ToolOutcome, Transcript, TurnBudget, TurnEvent, TurnState, WaitFor, step,
};
