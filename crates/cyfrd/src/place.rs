// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a home asks whoever hosts it for a place on a node that runs virtual
//! machines (`contracts/vectors/place_wire.json`), at a socket of the home's own.
//!
//! What it asks for has a name that says nothing (`opus` draws it), how much
//! room it takes, and the node that has its disk, where one does. What it is
//! answered is where that node's Locus is, who that is, and what the home is
//! known there by. An answer that is none, and one of something else than was
//! asked, is as if none had come: the place may be held all the same, and is let
//! go of by its host.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use opus::LocusEndpoint;
use opus::ports::{LocusPlaces, NoPlace, Placed, Room};
use prima::json::{self, Members, Value};
use prima::locus::identity::Identities;
use prima::locus::worker::Root;
use prima::mac::key_from_hex;
use prima::task::BoxFuture;
use prima::{HomeId, Secret, jcs};
use tokio::time::timeout;

use crate::description::host_and_port;
use crate::homesock::{exchange, framed};
use crate::locus::Dial;

/// The wire's version, which every question and every answer says.
const VERSION: &str = "cyfr-place/v1";
/// The most bytes of a question, and of an answer.
const TEXT_BYTES: usize = 1_024;
const ANSWER_BYTES: usize = 16_384;
/// How long whoever answers takes at the most, and how much longer whoever asks
/// waits for it.
const ANSWERS_WITHIN: Duration = Duration::from_secs(10);
const WAITS_MORE: Duration = Duration::from_secs(1);

/// What is asked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Asks<'a> {
    Place {
        handle: &'a str,
        room: Room,
        /// The node that has its disk: that one or none.
        node: Option<&'a str>,
    },
    Release {
        handle: &'a str,
        node: &'a str,
        memory_bytes: u64,
        /// Whether nothing of the home is there any more.
        last: bool,
    },
}

impl Asks<'_> {
    /// It as it goes out, or none where it is more than a question may be, or
    /// has a number JSON does not spell.
    fn written(self, home: HomeId) -> Option<Vec<u8>> {
        let said: Vec<(&str, Value)> = match self {
            Self::Place { handle, room, node } => [
                ("op", "place".into()),
                ("handle", handle.into()),
                ("memory_bytes", room.memory_bytes.into()),
                ("processors", room.processors.into()),
            ]
            .into_iter()
            .chain(node.map(|node| ("node_id", node.into())))
            .collect(),
            Self::Release {
                handle,
                node,
                memory_bytes,
                last,
            } => vec![
                ("op", "release".into()),
                ("handle", handle.into()),
                ("node_id", node.into()),
                ("memory_bytes", memory_bytes.into()),
                ("last", Value::Bool(last)),
            ],
        };
        let of_all = [("v", VERSION.into()), ("home", home.as_str().into())];
        let said = said.into_iter().chain(of_all);
        let said: Members = said.map(|(name, it)| (name.to_owned(), it)).collect();
        let text = jcs::canonical(&Value::Object(said)).ok()?;
        (text.len() <= TEXT_BYTES).then(|| framed(text.as_bytes()))
    }
}

/// What it is answered.
enum Answer {
    Placed {
        handle: String,
        at: Box<At>,
    },
    Released {
        handle: String,
    },
    /// No node has room for it, or not the one it is to be on.
    Full {
        handle: String,
    },
    /// Nobody can say now.
    Unavailable,
    /// The socket is another home's.
    Refused,
}

/// Where a node's Locus is, who it is, and what the home is known there by.
struct At {
    node: String,
    address: String,
    builds: String,
    backends: String,
    service: String,
    identities: Identities,
    root: Root,
}

/// 32 lowercase hexadecimal digits.
fn is_node(text: &str) -> bool {
    let of = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
    text.len() == 32 && text.bytes().all(of)
}

/// Up to 64 letters, digits, `_` and `-`.
fn is_name(text: &str) -> bool {
    let of = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-');
    (1..=64).contains(&text.len()) && text.bytes().all(of)
}

fn text(said: &mut Members, name: &str) -> Option<String> {
    match said.remove(name)? {
        Value::Text(text) if !text.is_empty() => Some(text),
        _ => None,
    }
}

impl Answer {
    /// None for a text that is no answer.
    fn read(bytes: &[u8]) -> Option<Self> {
        let Ok(Value::Object(mut said)) = json::read(bytes) else {
            return None;
        };
        (text(&mut said, "v")? == VERSION).then_some(())?;
        let is = text(&mut said, "is")?;
        let of = |said: &mut Members| text(said, "handle").filter(|it| is_name(it));
        let answer = match is.as_str() {
            "placed" => Self::Placed {
                handle: of(&mut said)?,
                at: Box::new(At::read(&mut said)?),
            },
            "released" => Self::Released {
                handle: of(&mut said)?,
            },
            "full" => Self::Full {
                handle: of(&mut said)?,
            },
            "unavailable" => of(&mut said).map(|_| Self::Unavailable)?,
            "refused" => Self::Refused,
            _ => return None,
        };
        said.is_empty().then_some(answer)
    }
}

impl At {
    fn read(said: &mut Members) -> Option<Self> {
        let mut dialed = |name| host_and_port(said.remove(name)?);
        let (address, builds) = (dialed("address")?, dialed("builds")?);
        let backends = dialed("backends")?;
        let credential = text(said, "credential")?;
        let is_written = !credential.bytes().any(|b| b.is_ascii_uppercase());
        let credential = Secret::new(credential);
        let root = key_from_hex(&credential).filter(|_| is_written)?;
        Some(Self {
            node: text(said, "node_id").filter(|it| is_node(it))?,
            address,
            builds,
            backends,
            service: text(said, "service").filter(|it| prima::mac::is_value(it))?,
            identities: Identities::read(text(said, "identities")?.as_bytes()).ok()?,
            root: Root::new(root),
        })
    }
}

/// Whoever hosts the home, at the socket it was told of.
pub(crate) struct Places {
    at: PathBuf,
    home: HomeId,
}

impl Places {
    pub(crate) fn new(home: HomeId, at: PathBuf) -> Self {
        Self { at, home }
    }

    /// The answer. What came too late, or is none, is as if nothing had come.
    async fn asks(&self, asks: Asks<'_>) -> Option<Answer> {
        let asked = asks.written(self.home)?;
        let answered = exchange(&self.at, &asked, ANSWER_BYTES);
        let answered = timeout(ANSWERS_WITHIN + WAITS_MORE, answered).await;
        Answer::read(&answered.ok()?.ok()?)
    }
}

impl LocusPlaces for Places {
    fn place<'a>(
        &'a self,
        handle: &'a str,
        room: Room,
        node: Option<&'a str>,
    ) -> BoxFuture<'a, Result<Placed, NoPlace>> {
        Box::pin(async move {
            let asks = Asks::Place { handle, room, node };
            match self.asks(asks).await {
                Some(Answer::Placed { handle: of, at })
                    if of == handle && node.is_none_or(|node| node == at.node) =>
                {
                    Ok(Placed {
                        node: at.node,
                        endpoint: LocusEndpoint {
                            dial: Arc::new(Dial::to(at.address, at.identities)),
                            service: at.service,
                            root: at.root,
                            builds: Some(at.builds),
                            backends: Some(at.backends),
                        },
                    })
                }
                Some(Answer::Full { handle: of }) if of == handle => Err(NoPlace::Full),
                _ => Err(NoPlace::Unavailable),
            }
        })
    }

    fn release<'a>(
        &'a self,
        handle: &'a str,
        node: &'a str,
        memory_bytes: u64,
        last: bool,
    ) -> BoxFuture<'a, bool> {
        Box::pin(async move {
            let asks = Asks::Release {
                handle,
                node,
                memory_bytes,
                last,
            };
            let answer = self.asks(asks).await;
            matches!(answer, Some(Answer::Released { handle: of }) if of == handle)
        })
    }
}

#[cfg(test)]
#[path = "../tests/unit/place.rs"]
mod tests;
