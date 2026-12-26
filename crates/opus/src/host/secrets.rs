// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run is shown of a credential. The home never sees the value: the
//! teller seals it as the answer to this very call, for the runner that made
//! it, and the home passes it on unopened.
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
use prima::teller::{Recipient, RecipientKey};
use sanctum::cards::{Allowed, LineKind};

use super::egress::{NAMED, fact, unrenewed};
use super::{
    Guard, Guarded, LOST, Live, Looked, Of, answered, denied, once, provider, unplaced, unread,
};
use crate::locus::calls::{read_oauth_token, read_secret_get};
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
    ask_no: u64,
    /// As its guest named it.
    named: String,
}

impl Wanted {
    /// Whether `need` is one that has it.
    fn is_of(&self, need: &Need) -> bool {
        match self.callback {
            Callback::OauthToken => {
                need.kind.starts_with("oauth:") && provider(need).eq_ignore_ascii_case(&self.named)
            }
            _ => need.fields.contains(&self.named),
        }
    }

    /// What it is called where it is kept.
    fn field(&self) -> &str {
        match self.callback {
            Callback::OauthToken => ACCESS_TOKEN,
            _ => &self.named,
        }
    }

    /// The need of `runnable`'s it is of. One that is only ever attached to a
    /// request shows it to nobody, and one no need has is asked of nobody.
    fn need<'a>(&self, live: &Live<'_, '_>, runnable: &'a Runnable) -> Guard<&'a Need> {
        let its = || runnable.needs.iter().filter(|need| self.is_of(need));
        if let Some(need) = its().find(|need| need.attach.is_none()) {
            return Ok(need);
        }
        let attached = its().next().is_some();
        let (kind, message) = match self.callback {
            _ if attached => ("disclosure_refused", self.named.clone()),
            Callback::OauthToken => ("denied", format!("No need of its is for {}.", self.named)),
            _ => ("secret_denied", self.named.clone()),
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
        let guarded = Guarded {
            ask_no: self.ask_no,
            digest: Digest::of(format!("{}\n{}", self.callback.name(), self.named).as_bytes()),
            kind: LineKind::Secret {
                need: provider(need).to_owned(),
                field: self.field().to_owned(),
                to: of.reader(),
            },
            facts: vec![fact("Need", &need.name, false)],
            written: vec![self.named.clone()],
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
        let Some((ask_no, named)) = read_secret_get(args) else {
            return Answer::refused(LOST);
        };
        let callback = Callback::SecretGet;
        self.shows(
            of,
            Wanted {
                callback,
                ask_no,
                named,
            },
        )
        .await
    }

    /// The access token of an account at the provider a need is for.
    pub(super) async fn oauth_token(&self, of: Of, args: &Members) -> Answer {
        let Some((ask_no, named)) = read_oauth_token(args) else {
            return unread();
        };
        let callback = Callback::OauthToken;
        self.shows(
            of,
            Wanted {
                callback,
                ask_no,
                named,
            },
        )
        .await
    }

    async fn shows(&self, of: Of, wanted: Wanted) -> Answer {
        let Ok(endpoint) = self.locus.endpoint() else {
            return Answer::refused("unavailable");
        };
        let Ok(keys) = endpoint.root.attempt_keys(&of.call.attempt) else {
            return Answer::refused("unavailable");
        };
        let place = match self.place_of(of.run, Use::Ask).await {
            Ok(place) => place,
            Err(why) => return unplaced(&why, Answer::refused("unavailable")),
        };
        let (at, callback, named) = (of.clone(), wanted.callback, wanted.named.clone());
        let ask_no = wanted.ask_no;
        let allows = move |tx: &WriteTx<'_>, by: &Looked| wanted.allowed(tx, &at, by);
        let allowed = match self.guarded(&of, allows).await {
            Ok(allowed) => allowed,
            Err(stopped) => return stopped.answer(ask_no),
        };
        // Committed: from here on the attempt is one that holds it, whether
        // or not it is ever shown.
        let to = Recipient::Runner {
            key: RecipientKey::new(&keys.seal),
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
        // Sealed for one call and answered to nobody, it was shown to nobody.
        self.came(&of, post, Known::Answered).await;
        match shown {
            Ok(shown) => Answer::Sealed(shown.sealed),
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
