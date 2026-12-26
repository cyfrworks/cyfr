// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `disclose`: a value sealed for the one that may read it. What is sealed
//! is what that one's own wire carries: a runner's is the answer to its
//! host call (`host_api.json`), and a session's the environment of its
//! programs (`locus_backends.json`).

use std::collections::{BTreeMap, BTreeSet};

use prima::Generation;
use prima::locus::envelope::VERSION;
use prima::teller::{Disclosing, Held, Recipient, TellerRefusal, Variable};
use zeroize::Zeroizing;

use crate::document::{self, Document};
use crate::keyring::random;
use crate::teller::Teller;

/// `{"v":4,"ok":"…"}`, the answer that `text` is.
fn answer(text: &str) -> Zeroizing<Vec<u8>> {
    // The most an escape takes of one byte, and what is around it.
    let mut out = Zeroizing::new(Vec::with_capacity(6 * text.len() + 32));
    out.extend(format!("{{\"v\":{VERSION},\"ok\":").into_bytes());
    serde_json::to_writer(&mut *out, text).expect("a text is written to memory");
    out.push(b'}');
    out
}

/// The environment of `programs`, in which every one of `values` has a
/// place, or none.
fn environment(
    programs: &BTreeMap<String, BTreeMap<String, Variable>>,
    values: &[&str],
) -> Option<Zeroizing<Vec<u8>>> {
    let mut placed = BTreeSet::new();
    let mut length = 2;
    let mut filled: BTreeMap<&str, BTreeMap<&str, &str>> = BTreeMap::new();
    for (program, variables) in programs {
        length += 6 * program.len() + 6;
        let filled = filled.entry(program).or_default();
        for (name, variable) in variables {
            let text = match variable {
                Variable::Text(text) => text,
                Variable::Value(at) => {
                    placed.insert(*at);
                    *values.get(*at)?
                }
            };
            length += 6 * (name.len() + text.len()) + 6;
            filled.insert(name, text);
        }
    }
    let mut out = Zeroizing::new(Vec::with_capacity(length));
    serde_json::to_writer(&mut *out, &filled).expect("an environment is written to memory");
    (placed.len() == values.len()).then_some(out)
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
        if !held.iter().all(|held| to.is_of(held.binding.athanor)) {
            return Err(TellerRefusal::RecipientRefused);
        }
        let texts = documents
            .iter()
            .zip(values)
            .map(|(document, value)| document.disclosed(&value.field))
            .collect::<Option<Vec<_>>>()
            .ok_or(TellerRefusal::FieldAbsent)?;
        let plain = match (to, texts.as_slice()) {
            (Recipient::Runner { .. }, [text]) => answer(text),
            (Recipient::Runner { .. }, _) => return Err(TellerRefusal::RecipientRefused),
            (Recipient::Session { programs, .. }, texts) => {
                environment(programs, texts).ok_or(TellerRefusal::RecipientRefused)?
            }
        };
        to.seal(&plain, &random())
            .map_err(|_| TellerRefusal::RecipientRefused)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_answer_is_the_one_a_home_writes() {
        for text in ["s3cr3t", "a \"quoted\"\\ one\n\u{1}é"] {
            let written = prima::locus::envelope::write_ok(&text.into());
            assert_eq!(*answer(text), written.into_bytes());
        }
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
        assert!(environment(&programs, &["sk-1"]).is_none());
        assert!(environment(&programs, &["sk-1", "k2", "k3"]).is_none());
    }
}
