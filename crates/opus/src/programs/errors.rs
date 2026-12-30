// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a server of tools wrote of its errors as it last ended by itself.
//!
//! The service says the end of it, masked, as it says how the process ended,
//! and so of no other process. It is held here for its person until the program
//! ends so again, is removed, or the home stops, and is stored and logged
//! nowhere. Of a program that is given a credential it passes the teller's mask
//! first, as all does that such a program writes, and what cannot be masked is
//! shown to nobody. Of a program that keeps a folder it is only known how much it was:
//! that may be of what its person signed in with there.

use std::collections::BTreeMap;
use std::sync::Mutex;

use prima::{AthanorId, Refusal};
use sanctum::Admitted;

use super::held::{Live, lock};
use super::{NO_PROGRAM, Programs, rows};
use crate::ops::{ProgramErrors, ProgramErrorsAnswer};

/// What is known of it.
pub(super) enum Errors {
    /// The end of it, as it may be shown.
    Said(String),
    /// How many bytes, of a program that keeps a folder.
    Kept(u64),
    /// There is some that could not be masked, and that nobody is shown.
    Unshown,
    Nothing,
}

/// The last of each program and when it ended, by whose it is and what the
/// service knows it by.
#[derive(Default)]
pub(super) struct Wrote(Mutex<BTreeMap<(AthanorId, String), (Errors, u64)>>);

impl Wrote {
    /// The process of `live` wrote `errors`, and ended by itself, which was heard
    /// at `at`.
    pub(super) fn wrote(&self, live: &Live, errors: Errors, at: u64) {
        let of = (live.athanor, live.server.clone());
        lock(&self.0).insert(of, (errors, at));
    }

    /// The program is another now, or there is none any more.
    pub(super) fn forgets(&self, athanor: AthanorId, server: &str) {
        lock(&self.0).remove(&(athanor, server.to_owned()));
    }

    pub(super) fn is_erased(&self, athanor: AthanorId) {
        lock(&self.0).retain(|(of, _), _| *of != athanor);
    }
}

impl Programs<'_> {
    /// What the program that `op` names last wrote of its errors, as far as
    /// that is known.
    pub async fn errors(
        &self,
        op: Admitted<ProgramErrors>,
    ) -> Result<ProgramErrorsAnswer, Refusal> {
        let named = self.opus.sanctum.store().read(move |tx| {
            let owner = op.enter(tx)?;
            let program = rows::program(&tx.athanor(&owner), &op.args().program)?;
            let program = program.ok_or(NO_PROGRAM)?;
            Ok::<_, Refusal>((program.name, (owner.athanor(), program.server)))
        });
        let (program, of) = named.await?;
        let known = lock(&self.opus.held.errors.0);
        Ok(match known.get(&of) {
            Some((Errors::Said(text), at)) if !text.trim().is_empty() => {
                ProgramErrorsAnswer::Said {
                    program,
                    at: *at,
                    text: text.clone(),
                }
            }
            Some((Errors::Kept(bytes), at)) => ProgramErrorsAnswer::Withheld {
                program,
                at: *at,
                bytes: *bytes,
            },
            Some((Errors::Unshown, at)) => ProgramErrorsAnswer::Unshown { program, at: *at },
            Some((Errors::Said(_) | Errors::Nothing, _)) | None => {
                ProgramErrorsAnswer::Nothing { program }
            }
        })
    }
}
