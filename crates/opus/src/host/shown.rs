// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a card would show of a call whose attempt was shown a credential.
//!
//! The teller looks at it before the Gate does: at every text the card, or
//! a standing answer to it, would say, as the home writes it and as the guest
//! did. Where masking would change any of it the call is refused. No card is
//! raised, no answer is matched, and nothing of the call is written down. A
//! transaction waits for no teller, so one that comes to such a text is
//! undone, the text is looked at, and the call is decided from its beginning.

use arca::{Lane, StoreError, WriteTx};
use prima::dest::Destination;
use prima::{Generation, Refusal, RunId};
use sanctum::cards::{Fact, LineKind, To};

use super::{Halt, Of, by_number};
use crate::Opus;
use crate::locus::host::Answer;

/// What comes of a step that may ask a guarded call.
pub(super) type Guard<T> = Result<T, Halt<String>>;

/// Why a guarded call was not put to the Gate.
pub(super) enum Unasked {
    /// Its card would show this, and the teller has not looked at it.
    Shows(String),
    Failed(Refusal),
}

impl From<Refusal> for Unasked {
    fn from(why: Refusal) -> Self {
        Self::Failed(why)
    }
}

impl From<StoreError> for Unasked {
    fn from(why: StoreError) -> Self {
        Self::Failed(why.into())
    }
}

impl From<Unasked> for Halt<String> {
    fn from(why: Unasked) -> Self {
        match why {
            Unasked::Shows(text) => Self::Shows(text),
            Unasked::Failed(why) => Self::Failed(why),
        }
    }
}

/// The text the teller found none of an attempt's credentials in. Only
/// `Opus::looks` makes one that is of any.
#[derive(Clone, Default)]
pub(super) struct Looked(Option<String>);

impl Looked {
    /// Holds what `holder` would have shown, if it holds a credential, to
    /// what the teller looked at.
    pub(super) fn holds(&self, holder: bool, text: impl FnOnce() -> String) -> Result<(), Unasked> {
        if !holder {
            return Ok(());
        }
        let text = text();
        if self.0.as_ref() == Some(&text) {
            Ok(())
        } else {
            Err(Unasked::Shows(text))
        }
    }
}

/// Every text a card of `kind` could say, with its `facts` and what its guest
/// wrote where the card has it in another spelling.
pub(super) fn text(kind: &LineKind, facts: &[Fact], written: &[String]) -> String {
    let texts = match kind {
        LineKind::Http { host, .. } => vec![host.clone()],
        LineKind::Credential {
            need,
            destination,
            placement,
            to:
                To {
                    method: _,
                    host,
                    path,
                },
        } => {
            let Destination {
                hosts,
                scheme: _,
                port: _,
                methods: _,
                paths,
            } = destination;
            let hosts = hosts.iter().map(ToString::to_string);
            let paths = paths.iter().map(ToString::to_string);
            let placement = placement.to_string();
            let to = [need, host, path, &placement].into_iter().cloned();
            to.chain(hosts).chain(paths).collect::<Vec<_>>()
        }
        LineKind::Storage {
            path,
            action: _,
            declared,
            // All that is new was looked through before its person was asked
            // (`Opus::brought`), and the rest is what the file holds already.
            writes: _,
        } => vec![path.clone(), declared.clone()],
        LineKind::Secret {
            need,
            field,
            addresses,
            to: _,
        } => {
            let said = [need, field].into_iter().chain(addresses);
            said.cloned().collect()
        }
        LineKind::Ask {
            action,
            summary,
            payload,
        } => vec![action.clone(), summary.clone(), payload.clone()],
        LineKind::Tool { server, tool } => vec![server.clone(), tool.clone()],
        LineKind::Move {
            path,
            to,
            declared: [from, into],
        } => [path, to, from, into].into_iter().cloned().collect(),
        LineKind::Operation {
            operation: _,
            on,
            called,
            entry: _,
            registry,
            elsewhere: _,
        } => {
            let registry = registry.iter().map(|it| it.address.clone());
            let named = std::iter::once(on.clone()).chain(called.clone());
            named.chain(registry).collect()
        }
        // Who reads it is not its words, which are its facts.
        LineKind::Aloud { widening: _ } => Vec::new(),
    };
    with(texts, facts, written)
}

/// What a run says where others read, as its card has it.
pub(super) fn words(facts: &[Fact]) -> String {
    with(Vec::new(), facts, &[])
}

/// Each text by itself, and all of them run together, which has a credential
/// whole that two of them halve.
fn with(mut texts: Vec<String>, facts: &[Fact], written: &[String]) -> String {
    for Fact {
        label,
        value,
        untrusted: _,
        kind: _,
    } in facts
    {
        texts.extend([label.clone(), value.clone()]);
    }
    texts.extend_from_slice(written);
    let together = texts.concat();
    texts.push(together);
    texts.join("\n")
}

/// Why a step that asks a guarded call came to nothing.
pub(super) enum Stopped {
    Answered(Answer),
    /// A card of it would show a credential.
    Tells,
    /// The teller could not look, so nobody can say what a card would show.
    Unlooked,
    /// The home could not decide it, or cannot say whether it did.
    Failed(Refusal),
    /// It was allowed, and what it was to do was refused. Nothing is kept,
    /// and no yes is used up.
    Undone(Refusal),
}

impl Stopped {
    /// What the call under a number is answered. That its card would tell is
    /// said by the number alone.
    pub(super) fn answer(self, ask_no: u64) -> Answer {
        match self {
            Self::Answered(answer) => answer,
            Self::Tells => by_number("line_denied", ask_no),
            Self::Unlooked | Self::Failed(_) | Self::Undone(_) => Answer::refused("unavailable"),
        }
    }
}

impl Opus {
    /// `f`, in a transaction of the writer, as `step` runs one, for a call
    /// that may be asked about. It is run again once the teller has looked at
    /// what it would show, and nothing is kept of the run before.
    pub(super) async fn guarded<T: Send + 'static>(
        &self,
        of: &Of,
        f: impl Fn(&WriteTx<'_>, &Looked) -> Guard<T> + Clone + Send + 'static,
    ) -> Result<T, Stopped> {
        let mut looked = Looked::default();
        loop {
            let (f, by) = (f.clone(), looked);
            let store = self.sanctum.store();
            let done = store.write(Lane::Normal, move |tx| match f(tx, &by) {
                Ok(done) => Ok(Ok(done)),
                Err(Halt::Answered(answer)) => Ok(Err(answer)),
                Err(undone) => Err(undone),
            });
            looked = match done.await {
                Ok(Ok(done)) => return Ok(done),
                Ok(Err(answer)) | Err(Halt::Answered(answer)) => {
                    return Err(Stopped::Answered(answer));
                }
                Err(Halt::Failed(why)) => return Err(Stopped::Failed(why)),
                Err(Halt::Undone(why)) => return Err(Stopped::Undone(why)),
                Err(Halt::Shows(text)) => match self.looks((of.run, of.fence), text).await {
                    Ok(Some(looked)) => looked,
                    Ok(None) => return Err(Stopped::Tells),
                    Err(_) => return Err(Stopped::Unlooked),
                },
            };
        }
    }

    /// Has the teller look at `text` for whatever the attempt `of` of a run
    /// was shown. None where it found any of it.
    pub(super) async fn looks(
        &self,
        of: (RunId, Generation),
        text: String,
    ) -> Result<Option<Looked>, Refusal> {
        let masked = self.masks(of, &text, false).await?;
        Ok((masked == text).then_some(Looked(Some(text))))
    }
}
