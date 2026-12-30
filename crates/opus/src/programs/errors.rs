// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a server of tools wrote of its errors as it last ended by itself.
//!
//! The service has the end of it, masked, until another process of the program
//! begins, or it runs the program no more. It is asked for before either, and
//! when its person wants to know, and by nobody who ends a session. It is held
//! here for its person until the program ends so again, is removed, or the home
//! stops, and is stored and logged nowhere. Of a program that keeps a folder it
//! is only known how much it was: that may be of what its person signed in with
//! there.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::{AthanorId, Refusal, RunId};
use sanctum::Admitted;
use tokio::time::timeout;

use super::held::{Live, Owner, lock};
use super::resume::nonce;
use super::{NO_PROGRAM, Programs, rows};
use crate::Opus;
use crate::core::session::Over;
use crate::locus::backends::OwnerVersion;
use crate::locus::backends::answer::{ProgramReport, Reported};
use crate::ops::program::Way;
use crate::ops::{ProgramErrors, ProgramErrorsAnswer};

/// The most of it that is held of one program.
const MAX_CHARS: usize = 8_192;
/// How long whoever needs it waits for it.
const WITHIN: Duration = Duration::from_secs(2);

/// It, of which session it is, and when that ended.
struct Wrote {
    session: RunId,
    at: u64,
    errors: Known,
}

enum Known {
    /// The service has it yet, which runs the program as this.
    There(Arc<Owner>),
    Here(Reported),
}

/// The last of each program, by whose it is and what the service knows it by.
#[derive(Default)]
pub(super) struct Errors(Mutex<BTreeMap<(AthanorId, String), Wrote>>);

impl Errors {
    /// The program is another now, or there is none any more.
    pub(super) fn forgets(&self, athanor: AthanorId, server: &str) {
        lock(&self.0).remove(&(athanor, server.to_owned()));
    }

    pub(super) fn is_erased(&self, athanor: AthanorId) {
        lock(&self.0).retain(|(of, _), _| *of != athanor);
    }
}

/// The last `most` characters of `text`.
fn end_of(text: &str, most: usize) -> &str {
    let past = text.chars().count().saturating_sub(most);
    let at = text.char_indices().nth(past).map_or(text.len(), |it| it.0);
    &text[at..]
}

impl Opus {
    /// What `live` wrote of its errors is to be known, where it is a server of
    /// tools that ended as `over` says by itself.
    pub(super) fn owes_errors(&self, live: &Live, over: &Over) {
        let is_its_own = over.is_exit() || over.is_fault();
        if live.way != Way::Mcp || !is_its_own {
            return;
        }
        let Some(asked) = live.asked() else {
            return;
        };
        let mut known = lock(&self.held.errors.0);
        let of = (live.athanor, live.server.clone());
        // Its end may be told more than once.
        if known.get(&of).is_none_or(|it| it.session != live.id) {
            let wrote = Wrote {
                session: live.id,
                at: self.sanctum.store().now().0,
                errors: Known::There(asked.owner),
            };
            known.insert(of, wrote);
        }
    }

    /// How the program that `owner` runs fares, by the service, unless it does
    /// not say in time.
    pub(super) async fn reported(&self, owner: &Owner) -> Option<ProgramReport> {
        let reported = async {
            let locus = self.loci.programs_now(owner.of.athanor).ok()?;
            let (backends, by) = (locus.backends().ok()?, self.controller(&owner.of.boot));
            let version = OwnerVersion::from(&owner.of);
            let owners = vec![version.owner.clone()];
            let reports = backends.status(&by, owners, nonce().ok()?).await.ok()?;
            let report = reports.into_iter().find(|it| it.of == version)?;
            report.programs.into_iter().next()
        };
        timeout(WITHIN, reported).await.ok().flatten()
    }

    /// Holds what the program that `owner` runs wrote of its errors, where
    /// that is only there yet. One the service does not tell of in time stays
    /// unknown.
    pub(super) async fn hears_errors(&self, owner: &Arc<Owner>) {
        let of = (owner.of.athanor, owner.of.server.clone());
        let is_there =
            |it: &Wrote| matches!(&it.errors, Known::There(by) if Arc::ptr_eq(by, owner));
        let session = {
            let known = lock(&self.held.errors.0);
            known
                .get(&of)
                .filter(|it| is_there(it))
                .map(|it| it.session)
        };
        let Some(session) = session else {
            return;
        };
        let Some(errors) = self.reported(owner).await.map(|it| it.errors) else {
            return;
        };
        let errors = match errors {
            Reported::Scratch { stderr_tail } => Reported::Scratch {
                stderr_tail: end_of(&stderr_tail, MAX_CHARS).to_owned(),
            },
            kept @ Reported::Kept { .. } => kept,
        };
        let mut known = lock(&self.held.errors.0);
        if let Some(wrote) = known.get_mut(&of).filter(|it| it.session == session) {
            wrote.errors = Known::Here(errors);
        }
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
        let there = match lock(&self.opus.held.errors.0).get(&of).map(|it| &it.errors) {
            Some(Known::There(owner)) => Some(owner.clone()),
            Some(Known::Here(_)) | None => None,
        };
        if let Some(owner) = there {
            self.opus.hears_errors(&owner).await;
        }
        let known = lock(&self.opus.held.errors.0);
        let wrote = known.get(&of).map(|it| (it.at, &it.errors));
        Ok(match wrote {
            Some((at, Known::Here(Reported::Scratch { stderr_tail })))
                if !stderr_tail.trim().is_empty() =>
            {
                ProgramErrorsAnswer::Said {
                    program,
                    at,
                    text: stderr_tail.clone(),
                }
            }
            Some((at, Known::Here(Reported::Kept { stderr_bytes }))) if *stderr_bytes > 0 => {
                ProgramErrorsAnswer::Withheld {
                    program,
                    at,
                    bytes: *stderr_bytes,
                }
            }
            Some(_) | None => ProgramErrorsAnswer::Nothing { program },
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_end_of_what_was_written_is_held_and_no_character_is_cut() {
        assert_eq!(end_of("héllo", 9), "héllo");
        assert_eq!(end_of("héllo", 4), "éllo");
        assert_eq!(end_of("", 4), "");
    }
}
