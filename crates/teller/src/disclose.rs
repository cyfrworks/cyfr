// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `disclose`: a value sealed for the one that may read it. What is sealed
//! is what that one's own wire carries: a runner's is the answer to its
//! host call (`host_api.json`), and a session's the environment of its
//! programs (`locus_backends.json`).

use std::collections::{BTreeMap, BTreeSet};
use std::io;

use prima::Generation;
use prima::locus::envelope::VERSION;
use prima::seal::{IV_BYTES, TAG_BYTES};
use prima::teller::{Disclosing, Held, MAX_FRAME_BYTES, Recipient, TellerRefusal, Variable};
use serde::Serialize;
use zeroize::Zeroizing;

use crate::document::{self, Document};
use crate::keyring::random;
use crate::teller::Teller;

/// The most that is disclosed at once: what, sealed, the one frame that
/// answers it has room for.
const MAX_DISCLOSED_BYTES: usize = {
    let sealed = MAX_FRAME_BYTES - br#"{"answer":"disclosed","sealed":""}"#.len();
    // Base64 has 3 bytes in 4 characters.
    sealed * 3 / 4 - IV_BYTES - TAG_BYTES
};

/// So many bytes of room, of which what is written takes its own and is not
/// kept.
struct Room(usize);

impl io::Write for Room {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let left = self.0.checked_sub(bytes.len());
        self.0 = left.ok_or(io::ErrorKind::FileTooLarge)?;
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// `what` as JSON, in one buffer of its own length. That is counted first,
/// and no buffer is made for more than `most`: one value may be asked for in
/// thousands of places.
pub(crate) fn written(
    what: &impl Serialize,
    most: usize,
) -> Result<Zeroizing<Vec<u8>>, TellerRefusal> {
    let mut room = Room(most);
    serde_json::to_writer(&mut room, what).map_err(|_| TellerRefusal::TooLarge)?;
    let length = most - room.0;
    let mut out = Zeroizing::new(Vec::with_capacity(length));
    serde_json::to_writer(&mut *out, what).expect("a document is written to memory");
    Ok(out)
}

/// `{"v":4,"ok":"…"}`, the answer that a text is.
#[derive(Serialize)]
struct Told<'a> {
    v: u64,
    ok: &'a str,
}

fn answer(text: &str) -> Result<Zeroizing<Vec<u8>>, TellerRefusal> {
    written(
        &Told {
            v: VERSION,
            ok: text,
        },
        MAX_DISCLOSED_BYTES,
    )
}

/// The environment of `programs`, in which every one of `values` has a
/// place, or none.
fn environment(
    programs: &BTreeMap<String, BTreeMap<String, Variable>>,
    values: &[&str],
) -> Result<Zeroizing<Vec<u8>>, TellerRefusal> {
    let mut placed = BTreeSet::new();
    let mut filled: BTreeMap<&str, BTreeMap<&str, &str>> = BTreeMap::new();
    for (program, variables) in programs {
        let filled = filled.entry(program).or_default();
        for (name, variable) in variables {
            let text = match variable {
                Variable::Text(text) => text,
                Variable::Value(at) => {
                    placed.insert(*at);
                    *values.get(*at).ok_or(TellerRefusal::RecipientRefused)?
                }
            };
            filled.insert(name, text);
        }
    }
    if placed.len() < values.len() {
        return Err(TellerRefusal::RecipientRefused);
    }
    written(&filled, MAX_DISCLOSED_BYTES)
}

impl Teller {
    /// The credentials `held` names, each one that may be disclosed. What
    /// may not is not even opened.
    pub(crate) fn disclosable(
        &self,
        generation: Generation,
        held: &[Held],
    ) -> Result<Vec<Document>, TellerRefusal> {
        // Of nothing, nothing is asked.
        if held.is_empty() {
            return Err(TellerRefusal::Malformed);
        }
        let open = |held: &Held| {
            self.admits(held.binding.home, generation)?;
            if document::is_disclosable(&held.binding) {
                self.opened(generation, held)
            } else {
                Err(TellerRefusal::NotDisclosable)
            }
        };
        held.iter().map(open).collect()
    }

    pub(crate) fn disclose(
        &self,
        generation: Generation,
        values: &[Disclosing],
        to: &Recipient,
    ) -> Result<String, TellerRefusal> {
        let held: Vec<_> = values
            .iter()
            .map(|value| Held {
                binding: value.binding.clone(),
                envelope: value.envelope.clone(),
            })
            .collect();
        let documents = self.disclosable(generation, &held)?;
        let own = |held: &Held| to.is_of(held.binding.home, held.binding.athanor);
        if !held.iter().all(own) {
            return Err(TellerRefusal::RecipientRefused);
        }
        let texts = documents
            .iter()
            .zip(values)
            .map(|(document, value)| document.disclosed(&value.field))
            .collect::<Option<Vec<_>>>()
            .ok_or(TellerRefusal::FieldAbsent)?;
        let plain = match (to, texts.as_slice()) {
            (Recipient::Runner { .. }, [text]) => answer(text)?,
            (Recipient::Runner { .. }, _) => return Err(TellerRefusal::RecipientRefused),
            (Recipient::Session { programs, .. }, texts) => environment(programs, texts)?,
        };
        to.seal(&plain, &random())
            .map_err(|_| TellerRefusal::RecipientRefused)
    }
}

#[cfg(test)]
mod tests {
    use prima::teller::{Answer, Frame};

    use super::*;

    #[test]
    fn an_answer_is_the_one_a_home_writes() {
        for text in ["s3cr3t", "a \"quoted\"\\ one\n\u{1}é"] {
            let written = prima::locus::envelope::write_ok(&text.into());
            assert_eq!(*answer(text).unwrap(), written.into_bytes());
        }
    }

    /// What is disclosed is as long as its frame has room for, to the byte.
    #[test]
    fn the_most_that_is_disclosed_fills_its_frame() {
        let frame = |bytes: usize| {
            let sealed = "A".repeat(prima::seal::sealed_len(bytes));
            Frame::from(Answer::Disclosed { sealed }).write()
        };
        assert!(frame(MAX_DISCLOSED_BYTES).is_ok());
        assert!(frame(MAX_DISCLOSED_BYTES + 1).is_err());
        // Around the text are `{"v":4,"ok":""}`, and a quote is two bytes.
        let most = MAX_DISCLOSED_BYTES - 15;
        assert!(answer(&"a".repeat(most)).is_ok());
        assert_eq!(answer(&"a".repeat(most + 1)), Err(TellerRefusal::TooLarge));
        assert!(answer(&"\"".repeat(most / 2)).is_ok());
        let refused = answer(&"\"".repeat(most / 2 + 1));
        assert_eq!(refused, Err(TellerRefusal::TooLarge));
    }

    #[test]
    fn an_environment_has_every_value_in_its_place() {
        let text = |text: &str| Variable::Text(text.to_owned());
        let program = |variables: &[(&str, Variable)]| {
            let variables = variables.iter();
            let named = variables.map(|(name, variable)| ((*name).to_owned(), variable.clone()));
            named.collect::<BTreeMap<_, _>>()
        };
        let programs = BTreeMap::from([
            (
                "two".to_owned(),
                program(&[
                    ("NODE_ENV", text("production")),
                    ("A_KEY", Variable::Value(1)),
                ]),
            ),
            (
                "fetch".to_owned(),
                program(&[("API_TOKEN", Variable::Value(0))]),
            ),
            ("bare".to_owned(), program(&[])),
        ]);
        assert_eq!(
            *environment(&programs, &["sk-1", "k\"2"]).unwrap(),
            br#"{"bare":{},"fetch":{"API_TOKEN":"sk-1"},"two":{"A_KEY":"k\"2","NODE_ENV":"production"}}"#
        );
        // One that is asked for and not given, and one that goes nowhere.
        let refused = Some(TellerRefusal::RecipientRefused);
        assert_eq!(environment(&programs, &["sk-1"]).err(), refused);
        assert_eq!(environment(&programs, &["sk-1", "k2", "k3"]).err(), refused);
    }
}
