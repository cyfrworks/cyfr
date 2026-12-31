// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What crosses between a home and its Locus.
//!
//! Every wire here is the one the shipped Locus speaks, held to the vector
//! files it is held to.

pub mod attested;
pub mod authority;
pub mod envelope;
pub mod host_api;
pub mod identity;
pub mod instance;
pub mod pool;
pub mod recipient;
pub mod stream;
pub mod worker;

#[cfg(test)]
mod tests {
    use super::attested::VM;
    use super::host_api::{CALL, FRAME_LABEL, Half};
    use super::recipient::{DISCLOSED, ENVIRONMENT, RUNNER, SESSION};
    use super::worker::{
        ASSIGN, ATTEMPT_CALL, ATTEMPT_KEYS, ATTEMPT_SEAL, BACKENDS, BUILDS, DISPATCH_SEAL, LABEL,
    };
    use crate::mac::{Envelope, Field, derive};
    use crate::secret::Secret;

    /// Fails when one of `all` begins another, itself among them if it is
    /// there twice.
    fn none_begins_another(all: &[String]) {
        for (at, one) in all.iter().enumerate() {
            let others = all.iter().enumerate().filter(|(other, _)| *other != at);
            for (_, other) in others {
                assert!(!other.starts_with(one.as_str()), "{one:?} begins {other:?}");
            }
        }
    }

    /// A label names what a key is for, among those of one parent. It is
    /// hashed whole with what follows it, so one may begin another's text and
    /// each is still its own key.
    #[test]
    fn every_key_has_a_label_of_its_own() {
        let labels = [
            LABEL,
            BUILDS,
            BACKENDS,
            ASSIGN,
            DISPATCH_SEAL,
            ATTEMPT_CALL,
            ATTEMPT_SEAL,
        ];
        let parent = Secret::new([7; 32]);
        let key = |label| derive(&parent, label, &[Field::Text("same")]).ok().unwrap();
        for (at, one) in labels.into_iter().enumerate() {
            for other in &labels[at + 1..] {
                assert!(!key(one).eq_ct(&key(other)), "{one} {other}");
            }
        }
    }

    /// What a MAC, a signature or a seal covers begins with its whole domain
    /// and a line feed, which no domain holds: the bytes of one are never
    /// another's.
    #[test]
    fn no_signed_domain_begins_another() {
        let signed = |envelope: &Envelope| format!("{}/{}\n", envelope.label, envelope.kind);
        let sealed = [
            ATTEMPT_KEYS,
            FRAME_LABEL,
            Half::Body.label(),
            Half::Answer.label(),
            Half::Admits.label(),
            RUNNER,
            SESSION,
            DISCLOSED,
            ENVIRONMENT,
            VM,
        ];
        let mut domains = vec![signed(&CALL)];
        domains.extend(sealed.map(|label| format!("{label}\n")));
        none_begins_another(&domains);
        let nothing = CALL.canonical(&[], "").unwrap();
        assert!(nothing.starts_with(&signed(&CALL)), "{nothing:?}");
        // A document that is signed whole names its protocol as a member,
        // closed by a quote.
        let protocols = [
            crate::confirm::PROTOCOL,
            crate::identity::PROTOCOL,
            crate::identity::sign_in::PROTOCOL,
            crate::teller::VERSION,
        ];
        none_begins_another(&protocols.map(|protocol| format!("{protocol}\"")));
    }
}
