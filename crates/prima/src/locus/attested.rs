// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a Locus says of the VM that a person's programs run in.
//!
//! A program that waits for its next work may be asleep with its VM, saved
//! and resumed since. The Locus says which disk that VM has, the last
//! checkpoint that was made with it, and whether that is of the very VM that
//! runs now. It signs that with the key its homes know it by (`identity`), for
//! one athanor of one home, one start of its backends service and one opening
//! of that home. The service carries it, and can make none.
//!
//! What is signed is a label and the facts it is of, one on each line
//! (`mac::lines`), as for a recipient's key (`recipient`).

use crate::HomeId;
use crate::mac::{Field, InvalidField, lines};

/// What the Locus's word for a VM begins with.
pub(super) const VM: &str = "cyfr-locus/v1/backends/vm";

/// A disk's own identity: 16 bytes in lowercase hexadecimal.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Incarnation(String);

impl Incarnation {
    pub fn read(text: &str) -> Option<Self> {
        let of = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
        (text.len() == 32 && text.bytes().all(of)).then(|| Self(text.to_owned()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// What is said of a VM that runs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Vm {
    /// Which disk it has.
    pub disk: Incarnation,
    /// The sequence of the last checkpoint that was made with that disk, 0
    /// before any. It only rises.
    pub checkpoint: u64,
    /// Whether that checkpoint is of the very VM that runs, which went on from
    /// it or past it. False for one that booted since, and before any.
    pub resumed: bool,
}

/// Whom it is said of, and to.
#[derive(Debug, Clone, Copy)]
pub struct Of<'a> {
    pub home: HomeId,
    /// As that home names it.
    pub athanor: &'a str,
    /// What the Locus is called.
    pub service: &'a str,
    /// The start of its backends service that asked.
    pub boot: &'a str,
    /// The opening of the home it asked for.
    pub generation: u64,
}

/// What the Locus signs of `vm`.
pub fn statement(vm: &Vm, of: Of<'_>) -> Result<String, InvalidField> {
    let fields = [
        Field::Text(of.home.as_str()),
        Field::Text(of.athanor),
        Field::Text(vm.disk.as_str()),
        Field::Integer(vm.checkpoint),
        Field::Text(if vm.resumed { "true" } else { "false" }),
        Field::Text(of.service),
        Field::Text(of.boot),
        Field::Integer(of.generation),
    ];
    lines(VM, &fields)
}

#[cfg(test)]
mod tests {
    use ed25519_dalek::{Signature, VerifyingKey};

    use super::*;
    use crate::b64;
    use crate::locus::identity::Identities;
    use crate::testkit::{integer, text, vectors};

    #[test]
    fn a_vm_is_said_to_be_what_it_is_as_the_wire_has_it() {
        let homes = vectors("locus_homes");
        let one = Identities::read(text(&homes.cases("public")[0]["text"]).as_bytes()).unwrap();
        let (_, key) = one.keys().next().unwrap();
        let key = VerifyingKey::from_bytes(key).unwrap();
        let backends = vectors("locus_backends");
        let its = backends.section("vm");
        let of = Of {
            home: HomeId::parse(text(&its["home"])).unwrap(),
            athanor: text(&its["athanor"]),
            service: text(&its["service"]),
            boot: text(&its["boot"]),
            generation: integer(&its["generation"]),
        };
        let said = its["said"].as_array().unwrap();
        assert_eq!(said.len(), 3);
        for case in said {
            let vm = Vm {
                disk: Incarnation::read(text(&case["disk_incarnation"])).unwrap(),
                checkpoint: integer(&case["checkpoint_seq"]),
                resumed: case["resumed"].as_bool().unwrap(),
            };
            let statement = statement(&vm, of).unwrap();
            assert_eq!(statement, text(&case["statement"]), "{}", case["why"]);
            let signature = b64::decode_url(text(&case["signature"])).unwrap();
            let signature = Signature::from_slice(&signature).unwrap();
            let is_signed = key.verify_strict(statement.as_bytes(), &signature);
            assert!(is_signed.is_ok(), "{}", case["why"]);
        }
        let vm = Vm {
            disk: Incarnation::read(text(&said[0]["disk_incarnation"])).unwrap(),
            checkpoint: 0,
            resumed: false,
        };
        let none = Of { boot: "a b", ..of };
        assert_eq!(statement(&vm, none), Err(InvalidField(6)));
    }

    #[test]
    fn a_disk_has_one_way_to_be_written() {
        let one = "0f1e2d3c4b5a69788796a5b4c3d2e1f0";
        assert_eq!(Incarnation::read(one).unwrap().as_str(), one);
        for none in ["", &one[2..], &one.to_uppercase(), &one.replace('f', "g")] {
            assert_eq!(Incarnation::read(none), None, "{none}");
        }
    }
}
