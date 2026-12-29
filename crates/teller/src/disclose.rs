// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `disclose`: a value sealed for the one that may read it, by HPKE
//! (`hybrid.rs`). A runner reads the value its host call asked for
//! (`host_api.json`), and a session the environment of its programs
//! (`locus_backends.json`).
//!
//! Each of them drew its own key pair, and a Locus of the home's says so
//! (`loci.rs`). The home only carries that word here and the sealed value
//! back: it can have a value sealed to no key of its own.

use std::collections::{BTreeMap, BTreeSet};
use std::io;

use prima::locus::recipient::Disclosed;
use prima::teller::{Disclosing, Held, MAX_FRAME_BYTES, Recipient, TellerRefusal, Variable};
use prima::{Generation, HomeId, b64};
use serde::Serialize;
use zeroize::Zeroizing;

use crate::document::{self, Document};
use crate::hybrid::{self, Use, draws};
use crate::teller::Teller;

/// The characters of an encapsulated key: an uncompressed point of 65 bytes.
const ENC_CHARACTERS: usize = 87;
/// What the cipher adds to what it seals.
const TAG_BYTES: usize = 16;

/// The most that is disclosed at once: what, sealed, the one frame that
/// answers it has room for.
const MAX_DISCLOSED_BYTES: usize = {
    let around = br#"{"answer":"disclosed","ciphertext":"","enc":""}"#.len();
    // Base64 has 3 bytes in 4 characters.
    (MAX_FRAME_BYTES - around - ENC_CHARACTERS) * 3 / 4 - TAG_BYTES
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

    /// Seals `values` to `to`. Whether it is a recipient at all is known before
    /// anything is opened for it.
    pub(crate) fn disclose(
        &self,
        generation: Generation,
        values: &[Disclosing],
        to: &Recipient,
    ) -> Result<Disclosed, TellerRefusal> {
        let held: Vec<_> = values
            .iter()
            .map(|value| Held {
                binding: value.binding.clone(),
                envelope: value.envelope.clone(),
            })
            .collect();
        let home = held.first().ok_or(TellerRefusal::Malformed)?.binding.home;
        for held in &held {
            self.admits(held.binding.home, generation)?;
        }
        let own = |held: &Held| to.is_of(held.binding.home, held.binding.athanor, generation);
        if !held.iter().all(own) || !self.loci.vouch_for(to) {
            return Err(TellerRefusal::RecipientRefused);
        }
        let documents = self.disclosable(generation, &held)?;
        let texts = documents
            .iter()
            .zip(values)
            .map(|(document, value)| document.disclosed(&value.field))
            .collect::<Option<Vec<_>>>()
            .ok_or(TellerRefusal::FieldAbsent)?;
        let environment;
        let (of, plain) = match (to, texts.as_slice()) {
            (Recipient::Runner { .. }, [text]) => (Use::Runner, text.as_bytes()),
            (Recipient::Runner { .. }, _) => return Err(TellerRefusal::RecipientRefused),
            (Recipient::Session { programs, .. }, texts) => {
                environment = self::environment(programs, texts)?;
                (Use::Session, environment.as_slice())
            }
        };
        if plain.len() > MAX_DISCLOSED_BYTES {
            return Err(TellerRefusal::TooLarge);
        }
        sealed(of, home, to, plain).ok_or(TellerRefusal::RecipientRefused)
    }
}

/// `plain`, which `to` alone opens, and as what `home` disclosed it as alone.
/// None where its key is none, or a fact it is bound to has no line.
fn sealed(of: Use, home: HomeId, to: &Recipient, plain: &[u8]) -> Option<Disclosed> {
    let public = b64::decode_url(&to.key().public_key)?;
    let context = to.context(home).ok()?;
    let (info, aad) = (of.info(""), context.as_bytes());
    let (enc, ciphertext) = hybrid::seal(&mut draws(), &public, &info, aad, plain)?;
    Some(Disclosed {
        enc: b64::encode_url(&enc),
        ciphertext: b64::encode_url(&ciphertext),
    })
}

#[cfg(test)]
mod tests {
    use prima::teller::{Answer, Frame};

    use super::*;

    /// What is disclosed is as long as its frame has room for, to the byte.
    #[test]
    fn the_most_that_is_disclosed_fills_its_frame() {
        let frame = |bytes: usize| {
            let characters = |bytes: usize| b64::encode_url(&vec![0; bytes]);
            let enc = characters(65);
            assert_eq!(enc.len(), ENC_CHARACTERS);
            let ciphertext = characters(bytes + TAG_BYTES);
            Frame::from(Answer::Disclosed(Disclosed { enc, ciphertext })).write()
        };
        assert!(frame(MAX_DISCLOSED_BYTES).is_ok());
        assert!(frame(MAX_DISCLOSED_BYTES + 1).is_err());
        // Around the one text are `{"p":{"K":""}}`, and a quote is two bytes.
        let most = MAX_DISCLOSED_BYTES - 14;
        let of = |text: String| {
            let variables = BTreeMap::from([("K".to_owned(), Variable::Text(text))]);
            environment(&BTreeMap::from([("p".to_owned(), variables)]), &[]).map(drop)
        };
        assert_eq!(of("a".repeat(most)), Ok(()));
        assert_eq!(of("a".repeat(most + 1)), Err(TellerRefusal::TooLarge));
        assert_eq!(of("\"".repeat(most / 2)), Ok(()));
        let refused = of("\"".repeat(most / 2 + 1));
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
