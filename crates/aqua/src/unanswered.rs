// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Why a turn came to no answer, as whoever reads its thread is told: one of
//! the few reasons `thread.yaml` names, and of a program that could not go on
//! the home's own sentence for it. What a provider, a program or a reagent wrote
//! of it is in none of them.

use std::collections::BTreeMap;

use aqua_core::{EndReason, Phase};
use prima::{Class, Refusal};

use crate::ops::thread::Unanswered;

/// Why the turn at `phase` failed. None of one that did not.
pub(crate) fn why(phase: &Phase) -> Option<Unanswered> {
    match phase {
        Phase::Ended(EndReason::Failed(why)) => Some(of(why)),
        Phase::Ended(EndReason::Budget) => Some(Unanswered::Spent),
        Phase::Ended(EndReason::Timeout) => Some(Unanswered::TooLong),
        Phase::Ended(EndReason::Answered | EndReason::Stopped | EndReason::Waiting)
        | Phase::Idle
        | Phase::AwaitBrain
        | Phase::AwaitTool
        | Phase::AwaitCard => None,
    }
}

/// What kept the program of the turn at `phase` from answering, as the refusal
/// says it: the home's own sentence, and nothing the program wrote. None where
/// that says no more than that it did not answer.
pub(crate) fn says(phase: &Phase) -> Option<String> {
    let Phase::Ended(EndReason::Failed(why)) = phase else {
        return None;
    };
    let is_plain = ["program_brain_failed", "program_not_run"].contains(&why.reason.as_str());
    let is_one = !is_plain && (1..=MAX_SAYS).contains(&why.message.chars().count());
    (of(why) == Unanswered::ProgramFailed && is_one).then(|| why.message.to_string())
}

/// The most characters of that, as `thread.yaml` has it.
const MAX_SAYS: usize = 400;

/// How many turns ended by each reason that `unexplained` names.
pub type Unexplained = BTreeMap<String, u64>;

/// The longest name of a reason there is.
const MAX_NAME_BYTES: usize = 64;

/// The home's own name for why the turn at `phase` failed, where what its person
/// is told does not say which of many it was. A name that was read from a row
/// has to look like one.
pub(crate) fn unexplained(phase: &Phase) -> Option<&str> {
    let Phase::Ended(EndReason::Failed(why)) = phase else {
        return None;
    };
    let is_plain = matches!(of(why), Unanswered::NothingRuns | Unanswered::Fault);
    let name = why.reason.as_str();
    let is_name = |byte: u8| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'_';
    let is_one = (1..=MAX_NAME_BYTES).contains(&name.len()) && name.bytes().all(is_name);
    is_plain.then_some(if is_one { name } else { "unnamed" })
}

/// What a brain's refusal is to its person. What nothing here names is the
/// program's where it is of one, and is told by its class where it is not: it
/// may pass, or it is a fault.
fn of(why: &Refusal) -> Unanswered {
    match why.reason.as_str() {
        "model_key_missing" => Unanswered::KeyMissing,
        "model_key_elsewhere" => Unanswered::KeyElsewhere,
        "model_key_refused" => Unanswered::KeyRefused,
        "model_unknown" | "program_model_unknown" => Unanswered::ModelUnknown,
        "model_refused_request" | "program_refused_request" => Unanswered::NotTaken,
        "question_too_long" | "input_too_large" => Unanswered::TooMuch,
        "model_rate_limited" | "program_rate_limited" => Unanswered::ToldToWait,
        "model_unavailable" => Unanswered::ProviderSilent,
        "model_answer_unreadable" | "model_said_nothing" | "run_failed" => Unanswered::NothingSaid,
        "run_timed_out" => Unanswered::TooLong,
        "entry_not_found" => Unanswered::ReagentMissing,
        "entry_not_active" => Unanswered::ReagentOff,
        "version_unusable" => Unanswered::ReagentUnusable,
        "program_not_found" | "program_no_brain" => Unanswered::ProgramMissing,
        "program_signed_out" => Unanswered::ProgramSignedOut,
        "program_not_ready" | "program_outdated" | "program_unrunnable" => {
            Unanswered::ProgramNotReady
        }
        "program_being_installed" => Unanswered::ProgramInstalling,
        "program_permission_denied" => Unanswered::ProgramDenied,
        "program_folder_full" => Unanswered::FolderFull,
        "program_post_uncertain" | "program_uncertain" => Unanswered::ProgramUnsure,
        "program_no_room" => Unanswered::NothingRuns,
        // The Gate says the second, of a run it cannot say was started.
        "run_uncertain" | "answer_lost" => Unanswered::ModelUnsure,
        "run_lapsed" | "model_unanswered_by_person" => Unanswered::NobodyAllowed,
        "model_denied_by_person" => Unanswered::SaidNo,
        "run_stopped" => Unanswered::RunStopped,
        "storage_depleted" => Unanswered::NoRoom,
        "session_ended" => Unanswered::ProgramFailed,
        of if of.starts_with("program_") || of.starts_with("brain_") => Unanswered::ProgramFailed,
        _ => match why.class {
            Class::Unavailable => Unanswered::NothingRuns,
            Class::RateLimited => Unanswered::ToldToWait,
            _ => Unanswered::Fault,
        },
    }
}
