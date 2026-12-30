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

use arca::WriteTx;
use compendium::{Need, Runnable};
use prima::Class;
use prima::digest::Digest;
use prima::json::{Members, object};
use prima::locus::host_api::Callback;
use prima::teller::Recipient;
use sanctum::cards::{Allowed, LineKind};

use super::egress::{NAMED, fact};
use super::shown::Stopped;
use super::{
    Guard, Guarded, LOST, Live, Looked, Of, answered, denied, once, provider, unconnected,
    unplaced, unread,
};
use crate::locus::calls::{Showing, read_oauth_token, read_secret_get};
use crate::locus::host::Answer;
use crate::places::Use;
use crate::rows::Known;
use crate::{Opus, rows};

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

    /// Shows what is `wanted` to its runner. What the home could not do is told
    /// by when it was: a refusal until what its person allowed is used up, since
    /// nothing was begun, and a failure from then on. An account's token may be
    /// under renewal at its provider by then, and they are asked anew before the
    /// same is shown.
    async fn shows(&self, of: Of, wanted: Wanted) -> Answer {
        let place = match self.place_of(of.run, Use::Ask).await {
            Ok(place) => place,
            Err(why) => return unplaced(&why, Answer::refused("unavailable")),
        };
        let (at, callback) = (of.clone(), wanted.callback);
        let Showing { ask_no, named, to } = wanted.asked.clone();
        let allows = move |tx: &WriteTx<'_>, by: &Looked| wanted.allowed(tx, &at, by);
        let allowed = match self.guarded(&of, allows).await {
            Ok(allowed) => allowed,
            // Whether it was used up is not known.
            Err(Stopped::Failed(why)) if why.class == Class::Uncertain => return Answer::Unsure,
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
                return match why.class {
                    Class::SetupRequired => unconnected(&why.message),
                    _ => Answer::failed(&why.message),
                };
            }
        };
        let shown = place.discloses(vec![allowed], to).await;
        // Sealed for one call and answered to nobody, it was shown to nobody.
        self.came(&of, post, Known::Answered).await;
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
                _ => Answer::failed("The credential could not be handed over just now."),
            },
        }
    }
}
