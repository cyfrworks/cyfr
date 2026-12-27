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
mod cards;
mod links;
mod parse;
mod records;
mod turn;
mod words;

pub use brain::{Seen, asked, from_model, heard, to_model};
pub use capture::{CapturedMessage, CapturedTurn, MessageKind};
pub use cards::{
    Asks, CardEdit, CardLink, CardOf, Inside, MAX_AFTER, MAX_CARDS, MAX_CHOICES, MAX_KIND_CHARS,
    MAX_PARAMS_BYTES, MAX_TEXT_CHARS, MAX_TITLE_CHARS, Mark, Question, is_line, is_text, params,
};
pub use links::links;
pub use parse::{
    CANVAS_APPLY, CANVAS_READ, MAX_ARGS_BYTES, MAX_CALL_ID_BYTES, MAX_STATE_BYTES, PUT_CARDS,
    Parsed, SAY_ALOUD, WRITE_FRAME_STATE, form, parse, tools,
};
/// Whose rows something is in: a person's athanor or a shared thread.
pub use prima::ScopeId as Scope;
pub use prima::flow::Widening;
pub use records::{MESSAGE_POSTED, MessagePosted, TURN_ENDED, TurnEnded};
pub use turn::{
    BrainEnd, BrainRequest, CallId, CardsSpec, Decision, Delta, EndReason, FrameTarget, HeldWrite,
    MAX_MESSAGE_CHARS, MAX_RESULT_BYTES, Message, NewMessage, OwnThreadKind, PendingCall, Phase,
    Place, ScheduleNote, Settlement, StateKey, StepRecord, StopReason, TimerId, ToolCall, ToolList,
    ToolOutcome, Transcript, TurnBudget, TurnEvent, TurnState, WaitFor, step,
};
pub use words::{Board, Picture, Pointed, Sight};
