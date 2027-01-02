// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Programs a person runs apart from the home, and their sessions.
//!
//! A program is a command its person signed for, run by the backends service
//! of the home's Locus (`definitions`). A session of one is one process of
//! it, written down before it is asked for, held by one at a time, and ended
//! in one place (`sessions`). It is used at its terminal (`terminal`), as a
//! server of tools (`server`) or as what a person's Aqua thinks with
//! (`brain`). What it asks a provider with a key goes from here, and the
//! program never has the key (`keys`).
//!
//! One opening of the home speaks for its programs to the service
//! (`controller`), which believes nobody else. A program that waits may sleep
//! with its virtual machine, and is gone on with only on the Locus's word that
//! it is where it was (`resume`). What is owed to the service
//! stays owed until it says that it is done: a process that is to end is a
//! row, and a folder that is to go is one the service has and no row keeps.

pub(crate) mod brain;
mod controller;
mod definitions;
mod environment;
mod errors;
mod held;
mod keys;
mod output;
mod packs;
mod queue;
mod resume;
pub(crate) mod rows;
mod server;
mod sessions;
mod terminal;
mod user;
mod yields;

use prima::{Class, Reason, Refusal};

use crate::Opus;
use crate::locus::backends::Code;

pub use brain::{
    Brain, BrainAccount, BrainAnswer, BrainAsks, BrainBegan, BrainBlock, BrainCall, BrainChoice,
    BrainCounts, BrainFailure, BrainLeft, BrainModel, BrainModels, BrainNo, BrainOption, BrainOver,
    BrainPost, BrainPosted, BrainProgram, BrainQuestion, BrainRefused, BrainReplied, BrainReply,
    BrainRun, BrainSaid, BrainSession, BrainStart, BrainStatus, BrainStop, BrainTool,
    BrainToolKind, BrainUpdated, BrainUse, PROGRAM_PERMISSION_DENIED,
};
pub(crate) use held::Held;
pub use sessions::{PROGRAMS_CHANGED, SESSION_ENDED, SESSION_ENDS};
pub(crate) use sessions::{ends_under, entering, holds, written_down};
pub use terminal::Acted;
pub use user::ProgramUser;

/// The programs of the home's people.
pub struct Programs<'o> {
    pub(crate) opus: &'o Opus,
}

const NO_PROGRAM: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("program_not_found"),
    "You have no program with this name.",
);
const NO_SESSION: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("session_not_found"),
    "The program has no such session.",
);
/// The service was not heard to do it, and may have.
const NOT_KNOWN: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("program_uncertain"),
    "It isn't known whether the program got this.",
);
const UNANSWERED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("programs_unavailable"),
    "Programs can't run right now. Try again in a moment.",
);
const OTHER_RELEASE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("programs_other_release"),
    "What runs programs is on a different release than this CYFR. Ask an administrator to bring both to the same one.",
);
const BROKEN: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("program_not_run"),
    prima::FAULT,
);

/// Why the service did not do something it was asked for a session that goes
/// on, for its person.
const fn not_done(code: Code) -> Refusal {
    let (class, reason, sentence) = match code {
        Code::Capacity => (
            Class::Unavailable,
            "program_no_room",
            "There isn't enough room to run it right now. Stop something else, or try again later.",
        ),
        Code::HomeOverCap => (
            Class::Conflict,
            "program_folder_full",
            "The program's folder is full. Make it larger or empty it to run the program again.",
        ),
        Code::HostsUnresolved => (
            Class::Unavailable,
            "program_hosts_not_found",
            "None of the hosts the program can connect to was found.",
        ),
        // A Locus that does not know the home, or not by what it signs with, is
        // one that is not there for it, and may be the next time.
        Code::Unauthorized
        | Code::Unavailable
        | Code::GuardUnavailable
        | Code::NonceCacheFull
        | Code::Replay => return UNANSWERED,
        Code::Version => return OTHER_RELEASE,
        _ => return BROKEN,
    };
    Refusal::new(class, Reason::new(reason), sentence)
}
