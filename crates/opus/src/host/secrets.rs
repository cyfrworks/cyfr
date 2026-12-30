// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run is shown of a credential. The home never sees the value: the
//! teller seals it to a key that the runner drew and its Locus signed for, as
//! the answer to this very call, and the home passes it on unopened. It has
//! no key that opens it, and can name none of its own.
//!
//! An attempt that is shown one is a credential's holder for as long as it
//! goes on. That is written down with the leave to show it, before the teller
//! is asked, so that nothing it does or says is ever taken for what a run
//! does that holds none: it starts no child and calls no tool from then on,
//! and what it says is masked.
//!
//! What it writes to a file is looked through for all it was shown, and a
//! look says nothing of what is shown after it. So of one attempt, what is
//! shown and what is written take turns (`Turns`).

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError, Weak};

use arca::WriteTx;
use compendium::{Need, Runnable};
use prima::Class;
use prima::digest::Digest;
use prima::json::{Members, object};
use prima::locus::host_api::Callback;
use prima::teller::Recipient;
use prima::{Generation, RunId};
use sanctum::cards::{Allowed, LineKind};
use tokio::sync::{OwnedRwLockReadGuard, OwnedRwLockWriteGuard, RwLock};

use super::egress::{NAMED, fact, unrenewed};
use super::{
    Guard, Guarded, LOST, Live, Looked, Of, answered, denied, once, provider, unplaced, unread,
};
use crate::locus::calls::{Showing, read_oauth_token, read_secret_get};
use crate::locus::host::Answer;
use crate::places::Use;
use crate::rows::Known;
use crate::{Opus, rows};

/// Whose turn it is with each attempt: to be shown a credential, or to write
/// a file.
///
/// While a write of an attempt is on its way, from before the teller looks
/// through it until it is stored or refused, the attempt is shown nothing.
/// While it is shown something, from before that is decided until what came
/// of it is written down, nothing of its is written. So a write is looked
/// through for all its guest can have by the time it is stored. Writes go on
/// beside each other, and so does what other attempts do.
///
/// Whoever is given a turn has it until they let go of it, and nobody waits
/// in one for a person: a call that asks its person is answered that it
/// asked. The home's one process has them all.
#[derive(Default)]
pub(crate) struct Turns(Mutex<HashMap<(RunId, Generation), Weak<RwLock<()>>>>);

impl Turns {
    fn of(&self, of: &Of) -> Arc<RwLock<()>> {
        let mut all = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        // What nobody has, and nobody waits for, is nobody's turn.
        all.retain(|_, turn| turn.strong_count() > 0);
        let attempt = (of.run, of.fence);
        if let Some(turn) = all.get(&attempt).and_then(Weak::upgrade) {
            return turn;
        }
        let turn = Arc::new(RwLock::new(()));
        all.insert(attempt, Arc::downgrade(&turn));
        turn
    }

    /// The turn to show the attempt `of` something, once nothing of its is
    /// on its way to a file.
    async fn shows(&self, of: &Of) -> OwnedRwLockWriteGuard<()> {
        self.of(of).write_owned().await
    }

    /// The turn of one write of the attempt `of`, once it is being shown
    /// nothing.
    pub(super) async fn writes(&self, of: &Of) -> OwnedRwLockReadGuard<()> {
        self.of(of).read_owned().await
    }
}

/// The one thing an account shows: its token, as the teller names it.
const ACCESS_TOKEN: &str = "access_token";

/// What is asked for: a field of a need, or a provider's token.
#[derive(Clone)]
struct Wanted {
    callback: Callback,
    asked: Showing,
}

impl Wanted {
    /// Whether `need` is one that has it.
    fn is_of(&self, need: &Need) -> bool {
        match self.callback {
            Callback::OauthToken => {
                need.kind.starts_with("oauth:")
                    && provider(need).eq_ignore_ascii_case(&self.asked.named)
            }
            _ => need.fields.contains(&self.asked.named),
        }
    }

    /// What it is called where it is kept.
    fn field(&self) -> &str {
        match self.callback {
            Callback::OauthToken => ACCESS_TOKEN,
            _ => &self.asked.named,
        }
    }

    /// The need of `runnable`'s it is of. One that is only ever attached to a
    /// request shows it to nobody, and one no need has is asked of nobody.
    fn need<'a>(&self, live: &Live<'_, '_>, runnable: &'a Runnable) -> Guard<&'a Need> {
        let its = || runnable.needs.iter().filter(|need| self.is_of(need));
        if let Some(need) = its().find(|need| need.attach.is_none()) {
            return Ok(need);
        }
        let (attached, named) = (its().next().is_some(), &self.asked.named);
        let (kind, message) = match self.callback {
            _ if attached => ("disclosure_refused", named.clone()),
            Callback::OauthToken => ("denied", format!("No need of its is for {named}.")),
            _ => ("secret_denied", named.clone()),
        };
        denied(live, kind)?;
        answered(Answer::guest(kind, &message))
    }

    /// Decides it in the transaction that has the attempt be a holder.
    fn allowed(&self, tx: &WriteTx<'_>, of: &Of, looked: &Looked) -> Guard<Allowed> {
        let live = of.live(tx, false)?;
        let runnable = live.runnable(of)?;
        let need = self.need(&live, &runnable)?;
        if live.run.connection.is_some() {
            return answered(Answer::guest("connection_not_granted", NAMED));
        }
        let named = &self.asked.named;
        let guarded = Guarded {
            ask_no: self.asked.ask_no,
            digest: Digest::of(format!("{}\n{named}", self.callback.name()).as_bytes()),
            kind: LineKind::Secret {
                need: provider(need).to_owned(),
                field: self.field().to_owned(),
                to: of.reader(),
            },
            facts: vec![fact("Need", &need.name, false)],
            written: vec![named.clone()],
            stands: None,
        };
        let allowed = once(tx, of, &live, &runnable, looked, guarded)?;
        rows::holds_credential(&live.rows, of.run, of.fence)?;
        rows::posted(&live.rows, of.run, &of.post(self.callback), Known::Sent)?;
        Ok(allowed)
    }
}

impl Opus {
    /// One field of a credential a need of the manifest is for.
    pub(super) async fn secret_get(&self, of: Of, args: &Members) -> Answer {
        let Some(asked) = read_secret_get(args) else {
            return Answer::refused(LOST);
        };
        let callback = Callback::SecretGet;
        self.shows(of, Wanted { callback, asked }).await
    }

    /// The access token of an account at the provider a need is for.
    pub(super) async fn oauth_token(&self, of: Of, args: &Members) -> Answer {
        let Some(asked) = read_oauth_token(args) else {
            return unread();
        };
        let callback = Callback::OauthToken;
        self.shows(of, Wanted { callback, asked }).await
    }

    async fn shows(&self, of: Of, wanted: Wanted) -> Answer {
        let place = match self.place_of(of.run, Use::Ask).await {
            Ok(place) => place,
            Err(why) => return unplaced(&why, Answer::refused("unavailable")),
        };
        // Nothing of the attempt's is written from here until what came of
        // this is written down.
        let _turn = self.turns.shows(&of).await;
        let (at, callback) = (of.clone(), wanted.callback);
        let Showing { ask_no, named, to } = wanted.asked.clone();
        let allows = move |tx: &WriteTx<'_>, by: &Looked| wanted.allowed(tx, &at, by);
        let allowed = match self.guarded(&of, allows).await {
            Ok(allowed) => allowed,
            Err(stopped) => return stopped.answer(ask_no),
        };
        // Committed: from here on the attempt is one that holds it, whether
        // or not it is ever shown.
        let to = Recipient::Runner {
            key: to,
            call: Box::new((*of.call).clone()),
        };
        let post = of.post(callback);
        let allowed = match self.renewed(allowed).await {
            Ok(allowed) => allowed,
            Err(why) => {
                self.came(&of, post, Known::Answered).await;
                return unrenewed(&why);
            }
        };
        let shown = place.discloses(vec![allowed], to).await;
        // Sealed for one call and answered to nobody, it was shown to nobody:
        // it is answered once it is written down that it was.
        if let Err(unwritten) = self.written_down(&of, post, Known::Answered).await {
            return unwritten;
        }
        match shown {
            Ok(shown) => Answer::Ok(object([
                ("ciphertext", shown.ciphertext.as_str().into()),
                ("enc", shown.enc.as_str().into()),
            ])),
            Err(why) => match (why.class, why.reason.as_str()) {
                (Class::Forbidden, _) => Answer::guest("disclosure_refused", &named),
                (_, "field_absent") => Answer::guest("secret_denied", &named),
                (Class::SetupRequired, _) => {
                    let remedy = object([
                        ("kind", "oauth".into()),
                        ("provider", named.as_str().into()),
                    ]);
                    Answer::guest("setup_required", &why.message).with("remediation", remedy)
                }
                _ => Answer::refused("unavailable"),
            },
        }
    }
}
