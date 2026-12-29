// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who a disclosed value is sealed to, and how the Locus says so.
//!
//! What reads a disclosed value draws a key pair for itself, in its own
//! process: a runner one for each attempt, and the backends service one for
//! each of its starts. The Locus signs the public half with the key its homes
//! know it by (`identity`), as the key of that one recipient. The teller seals
//! to a key that is signed so and to no other, by the file that names the
//! home's Loci. The home carries the key and the signature between the two and
//! can make neither, so it opens nothing of what it carries.
//!
//! What is signed is a label and the facts it is of, one on each line
//! (`mac::lines`). No label begins another, and none is what TLS signs with
//! the same key: that begins with 64 spaces. A sealed value is bound to its
//! place in the same way: it opens as the answer to one call, or as the
//! environment of one owner version at one start of the service.

use serde::{Deserialize, Serialize};

use crate::HomeId;
use crate::locus::host_api::CallFields;
use crate::mac::{Field, InvalidField, lines};
use crate::teller::SessionOwner;

/// What the Locus's word for a runner's key begins with, and for the backends
/// service's.
pub(super) const RUNNER: &str = "cyfr-locus/v1/recipient/runner";
pub(super) const SESSION: &str = "cyfr-locus/v1/recipient/session";
/// What a value disclosed to either is bound to begins with.
pub(super) const DISCLOSED: &str = "cyfr-locus/v1/runtime/disclosed";
pub(super) const ENVIRONMENT: &str = "cyfr-locus/v1/backends/environment";

/// A recipient's public key, and the Locus's signature that it is one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Vouched {
    /// The uncompressed P-256 point, unpadded base64url.
    pub public_key: String,
    /// Ed25519, unpadded base64url.
    pub signature: String,
}

/// A value as its recipient alone opens it: HPKE's encapsulated key and
/// ciphertext, each unpadded base64url.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Disclosed {
    pub enc: String,
    pub ciphertext: String,
}

impl std::fmt::Debug for Disclosed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let length = self.ciphertext.len();
        write!(f, "a disclosed value of {length} sealed characters")
    }
}

/// What the Locus signs for the key `public_key` of the runner that makes
/// `call`: it is that attempt's, at that opening of its home, whichever of its
/// calls it is.
pub fn runner_statement(public_key: &str, call: &CallFields) -> Result<String, InvalidField> {
    let attempt = &call.attempt;
    lines(
        RUNNER,
        &[
            Field::Text(public_key),
            Field::Text(&attempt.athanor_id),
            Field::Text(&attempt.execution_id),
            Field::Text(&attempt.attempt),
            Field::Integer(attempt.generation),
            Field::Text(&attempt.service),
            Field::Text(&call.boot),
            Field::Text(&call.runner),
        ],
    )
}

/// What the Locus called `service` signs for the key `public_key` of its
/// backends service, for its start `boot`.
pub fn session_statement(
    public_key: &str,
    service: &str,
    boot: &str,
) -> Result<String, InvalidField> {
    let fields = [
        Field::Text(public_key),
        Field::Text(service),
        Field::Text(boot),
    ];
    lines(SESSION, &fields)
}

/// What the value that answers `call` is bound to.
pub fn runner_context(call: &CallFields) -> Result<String, InvalidField> {
    lines(DISCLOSED, &call.fields())
}

/// What the environment of the programs of `owner`, in `home`, is bound to at
/// the Locus called `service`.
pub fn session_context(
    home: HomeId,
    service: &str,
    owner: &SessionOwner,
) -> Result<String, InvalidField> {
    let athanor = owner.athanor.to_string();
    let fields = [
        Field::Text(home.as_str()),
        Field::Text(&athanor),
        Field::Text(&owner.server),
        Field::Integer(owner.generation),
        Field::Integer(owner.epoch),
        Field::Text(service),
        Field::Text(&owner.boot),
    ];
    lines(ENVIRONMENT, &fields)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use ed25519_dalek::{Signature, VerifyingKey};
    use serde_json::Value;

    use super::*;
    use crate::AthanorId;
    use crate::b64;
    use crate::locus::identity::Identities;
    use crate::locus::worker::Attempt;
    use crate::teller::Recipient;
    use crate::testkit::{integer, text, vectors};

    /// Whether the Locus the vectors know signed `statement` as `signature`.
    fn is_signed(statement: &str, signature: &str) -> bool {
        let homes = vectors("locus_homes");
        let one = Identities::read(text(&homes.cases("public")[0]["text"]).as_bytes()).unwrap();
        let (_, key) = one.keys().next().unwrap();
        let signature = Signature::from_slice(&b64::decode_url(signature).unwrap()).unwrap();
        let key = VerifyingKey::from_bytes(key).unwrap();
        key.verify_strict(statement.as_bytes(), &signature).is_ok()
    }

    fn vouched(of: &Value) -> Vouched {
        Vouched {
            public_key: text(&of["public_key"]).to_owned(),
            signature: text(&of["signature"]).to_owned(),
        }
    }

    fn call(fields: &Value) -> CallFields {
        let named = |name: &str| text(&fields[name]).to_owned();
        CallFields {
            attempt: Attempt {
                athanor_id: named("athanor_id"),
                execution_id: named("execution_id"),
                attempt: named("attempt"),
                fence: integer(&fields["fence"]),
                generation: integer(&fields["generation"]),
                service: named("service"),
            },
            boot: named("boot"),
            runner: named("runner"),
            member: named("member"),
            ts: integer(&fields["ts"]),
            nonce: named("nonce"),
        }
    }

    #[test]
    fn a_runners_key_is_said_and_its_values_are_bound_as_the_wire_has_it() {
        let (host, home) = (vectors("host_api"), HomeId::mint([9; 10]));
        let keys = host.cases("recipients");
        let guarded = host.section("guarded_cases")["secret"].as_array().unwrap();
        let mut shown = 0;
        for case in host.cases("calls").iter().chain(guarded) {
            let Some(disclosed) = case.get("disclosed") else {
                continue;
            };
            let its = |key: &&Value| key["attempt"] == case["fields"]["attempt"];
            let key = keys.iter().find(its).unwrap();
            let to = Recipient::Runner {
                key: vouched(key),
                call: Box::new(call(&case["fields"])),
            };
            assert_eq!(to.statement().as_deref(), Ok(text(&key["statement"])));
            assert!(is_signed(text(&key["statement"]), &to.key().signature));
            let context = to.context(home);
            assert_eq!(context.as_deref(), Ok(text(&disclosed["context"])));
            shown += 1;
        }
        assert_eq!(shown, 3);

        // The word for a key is for the attempt, whichever call it is: the
        // fence, the time and the nonce are what one call's value is bound to.
        let auth = vectors("worker_auth");
        let its = auth.section("recipient");
        assert_eq!(its, &keys[0]);
        let first = call(&host.cases("calls")[0]["fields"]);
        let said = runner_statement(text(&its["public_key"]), &first);
        assert_eq!(said.as_deref(), Ok(text(&its["statement"])));
        let mut later = first.clone();
        later.nonce.push('1');
        assert_ne!(runner_context(&later), runner_context(&first));
        assert_eq!(runner_statement("a b", &first), Err(InvalidField(0)));
    }

    #[test]
    fn the_services_key_is_said_and_an_environment_is_bound_as_the_wire_has_it() {
        let backends = vectors("locus_backends");
        let (its, sealed) = (backends.section("recipient"), backends.section("seal"));
        let owner = backends.section("owner");
        let session = |boot: &str| Recipient::Session {
            key: vouched(its),
            service: text(&its["service"]).to_owned(),
            owner: SessionOwner {
                athanor: AthanorId::parse(text(&owner["athanor"])).unwrap(),
                server: text(&owner["server"]).to_owned(),
                generation: integer(&owner["generation"]),
                epoch: integer(&owner["epoch"]),
                boot: boot.to_owned(),
            },
            programs: BTreeMap::new(),
        };
        let to = session(text(&its["boot"]));
        assert_eq!(to.statement().as_deref(), Ok(text(&its["statement"])));
        assert!(is_signed(text(&its["statement"]), &to.key().signature));
        let home = HomeId::parse("abcdefghijklmnop").unwrap();
        let context = to.context(home);
        assert_eq!(context.as_deref(), Ok(text(&sealed["context"])));
        assert_ne!(to.context(HomeId::mint([9; 10])), context);
        // A field no line carries.
        let none = session("a b");
        assert!(none.statement().is_err() && none.context(home).is_err());
    }
}
