// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who keeps, outside the home's file, how far the home has come: whoever
//! hosts it, at a socket of the home's own (`contracts/vectors/witness_wire.json`),
//! or its teller where nobody does.
//!
//! It is asked before the file is touched, and told once the home is this
//! process's and before anybody is let in. From then on Sanctum tells it of
//! each thing that is taken away. One connection has one question and its
//! answer, so that a witness that was started again is found again by the next.

use std::io::{self, ErrorKind};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use prima::json::{self, Members, Value};
use prima::task::BoxFuture;
use prima::teller::Opening;
use prima::{Activation, Class, Generation, HomeId, Mark, Reason, Refusal, jcs};
use sanctum::{Custody, Witness};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::UnixStream;
use tokio::time::timeout;

/// The wire's version, which every question and every answer says.
const VERSION: &str = "cyfr-witness/v1";
/// The most bytes of either.
const MAX_BYTES: usize = 1_024;
/// How long whoever answers takes at the most, and how much longer whoever
/// asks waits for it.
const ANSWERS_WITHIN: Duration = Duration::from_secs(5);
const WAITS_MORE: Duration = Duration::from_secs(1);

const UNREACHED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("witness_unreached"),
    "The home's rollback witness does not answer.",
);
const REFUSED: Refusal = Refusal::new(
    Class::NotOwner,
    Reason::new("witness_refused"),
    "The rollback witness is another home's.",
);

/// A number is past what JSON spells exactly, and is told to nobody.
const UNWRITABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("witness_unwritable"),
    "How far the home has come cannot be written down.",
);

/// What is asked of it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Asks {
    Read,
    Report(Mark),
}

impl Asks {
    fn written(self, home: HomeId) -> Result<Vec<u8>, Refusal> {
        let (op, mark) = match self {
            Self::Read => ("read", None),
            Self::Report(mark) => ("report", Some(mark)),
        };
        let mut said = vec![
            ("v".to_owned(), VERSION.into()),
            ("home".to_owned(), home.as_str().into()),
            ("op".to_owned(), op.into()),
        ];
        if let Some(mark) = mark {
            said.push(("generation".to_owned(), mark.generation.get().into()));
            said.push(("authority_rev".to_owned(), mark.authority_rev.into()));
        }
        let text = jcs::canonical(&Value::Object(said.into_iter().collect()));
        Ok(framed(text.map_err(|_| UNWRITABLE)?.as_bytes()))
    }
}

/// `text` behind how long it is, the greatest byte of that first.
fn framed(text: &[u8]) -> Vec<u8> {
    let length = u32::try_from(text.len()).unwrap_or(u32::MAX);
    [&length.to_be_bytes(), text].concat()
}

/// What it answers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Answer {
    /// It has this on its disk.
    Kept(Mark),
    /// It was told of no opening of the home.
    Nothing,
    /// The home that asks is not the one the socket is of.
    Refused,
    /// It cannot say, or not whether it keeps what it was told.
    Unknown,
}

impl Answer {
    /// None for a text that is no answer.
    fn read(text: &[u8]) -> Option<Self> {
        let Ok(Value::Object(mut said)) = json::read(text) else {
            return None;
        };
        let number = |said: &mut Members, name| said.remove(name)?.as_integer();
        let version = said.remove("v")?;
        let is = said.remove("is")?;
        let answer = match is.as_text()? {
            "kept" => Self::Kept(Mark {
                generation: Generation::new(number(&mut said, "generation")?)?,
                authority_rev: number(&mut said, "authority_rev")?,
            }),
            "nothing" => Self::Nothing,
            "refused" => Self::Refused,
            "unknown" => Self::Unknown,
            _ => return None,
        };
        (version.as_text() == Some(VERSION) && said.is_empty()).then_some(answer)
    }
}

/// The socket of whoever hosts the home.
struct Host {
    at: PathBuf,
    home: HomeId,
}

impl Host {
    async fn exchange(&self, asked: &[u8]) -> io::Result<Vec<u8>> {
        let mut stream = UnixStream::connect(&self.at).await?;
        stream.write_all(asked).await?;
        let length = stream.read_u32().await? as usize;
        if length > MAX_BYTES {
            return Err(ErrorKind::InvalidData.into());
        }
        let mut text = vec![0; length];
        stream.read_exact(&mut text).await?;
        Ok(text)
    }

    /// The answer. What came too late, or is none, is as if nothing had come:
    /// it may be kept all the same, and is told again.
    async fn asks(&self, asks: Asks) -> Result<Answer, Refusal> {
        let asked = asks.written(self.home)?;
        let answered = timeout(ANSWERS_WITHIN + WAITS_MORE, self.exchange(&asked));
        let text = answered.await.map_err(|_| UNREACHED)?;
        let answer = text.ok().and_then(|text| Answer::read(&text));
        match (asks, answer) {
            (_, Some(Answer::Refused)) => Err(REFUSED),
            (Asks::Read, Some(answer @ (Answer::Kept(_) | Answer::Nothing))) => Ok(answer),
            // One that keeps less than it was told keeps nothing of it.
            (Asks::Report(mark), Some(answer @ Answer::Kept(kept))) if kept.covers(mark) => {
                Ok(answer)
            }
            _ => Err(UNREACHED),
        }
    }
}

enum By {
    Host(Host),
    /// The teller, which is greeted again each time.
    Teller(Custody, HomeId, Mutex<Option<Activation>>),
}

/// The home's witness, and what it said last that it has.
pub(crate) struct Keeper {
    by: By,
    kept: Mutex<Option<Mark>>,
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    // Nothing panics while it holds one of these.
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Keeper {
    /// Whoever hosts `home`, at the socket `at`, or its teller at `teller_at`.
    pub(crate) fn new(home: HomeId, at: Option<&Path>, teller_at: &Path) -> Self {
        match at {
            Some(at) => Self::by(By::Host(Host {
                at: at.to_owned(),
                home,
            })),
            None => Self::of_teller(Custody::new(teller_at), home),
        }
    }

    pub(crate) fn of_teller(custody: Custody, home: HomeId) -> Self {
        Self::by(By::Teller(custody, home, Mutex::default()))
    }

    fn by(by: By) -> Self {
        let kept = Mutex::default();
        Self { by, kept }
    }

    /// How far it says that the home has come, or none yet. A teller says it as
    /// it is asked for its floor, and is not asked twice.
    pub(crate) fn has(&self) -> BoxFuture<'_, Result<Option<Mark>, Refusal>> {
        Box::pin(async {
            let By::Host(host) = &self.by else {
                return Ok(None);
            };
            match host.asks(Asks::Read).await? {
                Answer::Kept(mark) => Ok(Some(mark)),
                _ => Ok(None),
            }
        })
    }

    /// The teller was greeted by `opening`: where it is the witness, it has
    /// that.
    pub(crate) fn greeted(&self, opening: Opening) {
        if let By::Teller(_, _, by) = &self.by {
            *lock(by) = Some(opening.activation);
            self.said(opening.mark());
        }
    }

    fn said(&self, kept: Mark) -> Mark {
        let mut held = lock(&self.kept);
        let has = held.map_or(kept, |had| had.furthest(kept));
        *held.insert(has)
    }

    async fn tells(&self, mark: Mark) -> Result<Mark, Refusal> {
        match &self.by {
            By::Host(host) => match host.asks(Asks::Report(mark)).await? {
                Answer::Kept(kept) => Ok(self.said(kept)),
                _ => Err(UNREACHED),
            },
            By::Teller(custody, home, by) => {
                let activation = (*lock(by)).ok_or(UNREACHED)?;
                let opening = Opening {
                    activation,
                    generation: mark.generation,
                    authority_rev: mark.authority_rev,
                };
                // It answers once that is on its disk.
                custody.hello(*home, Some(opening)).await?;
                Ok(self.said(mark))
            }
        }
    }
}

impl Witness for Keeper {
    fn kept(&self) -> Option<Mark> {
        *lock(&self.kept)
    }

    fn keeps(&self, mark: Mark) -> BoxFuture<'_, Result<Mark, Refusal>> {
        Box::pin(async move {
            match self.kept() {
                Some(kept) if kept.covers(mark) => Ok(kept),
                _ => self.tells(mark).await,
            }
        })
    }
}

#[cfg(test)]
#[path = "../../tests/unit/witness.rs"]
mod tests;
