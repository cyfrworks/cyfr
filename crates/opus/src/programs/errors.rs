// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a server of tools wrote of its errors as it last ended by itself.
//!
//! The service says the end of it, masked, as it says how the process ended,
//! and so of no other process. It is held here for its person until the program
//! ends so again, is removed, or the home stops, and is stored and logged
//! nowhere. Of a program that keeps a folder it is only known how much it was:
//! that may be of what its person signed in with there.

use std::collections::BTreeMap;
use std::sync::Mutex;

use prima::{AthanorId, Refusal};
use sanctum::Admitted;

use super::held::{Live, lock};
use super::{NO_PROGRAM, Programs, rows};
use crate::locus::backends::answer::Reported;
use crate::ops::program::Way;
use crate::ops::{ProgramErrors, ProgramErrorsAnswer};

/// It, or that there was none, and when the process ended.
struct Wrote {
    at: u64,
    errors: Option<Reported>,
}

/// The last of each program, by whose it is and what the service knows it by.
#[derive(Default)]
pub(super) struct Errors(Mutex<BTreeMap<(AthanorId, String), Wrote>>);

impl Errors {
    /// The process of `live` wrote `errors`, and ended by itself, which is heard
    /// at `at`.
    pub(super) fn wrote(&self, live: &Live, errors: Option<Reported>, at: u64) {
        // At its terminal its person sees what a program writes, and a brain's
        // driver says why it ended.
        if live.way == Way::Mcp {
            let of = (live.athanor, live.server.clone());
            lock(&self.0).insert(of, Wrote { at, errors });
        }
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
        let wrote = known.get(&of);
        let wrote = wrote.and_then(|it| Some((it.at, it.errors.as_ref()?)));
        Ok(match wrote {
            Some((at, Reported::Scratch { stderr_tail })) if !stderr_tail.trim().is_empty() => {
                ProgramErrorsAnswer::Said {
                    program,
                    at,
                    text: stderr_tail.clone(),
                }
            }
            Some((at, Reported::Kept { stderr_bytes })) => ProgramErrorsAnswer::Withheld {
                program,
                at,
                bytes: *stderr_bytes,
            },
            Some((_, Reported::Scratch { .. })) | None => ProgramErrorsAnswer::Nothing { program },
        })
    }
}
