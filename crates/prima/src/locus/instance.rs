// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a home's ids are written on a wire several homes could share: the
//! home's id, a separator, and the id the home gave (`instance_wire.json`).

use crate::id::HomeId;
use crate::mac::MAX_VALUE_BYTES;

/// A local id no wire carries under this home.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unwritable;

/// Text naming no home and id.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unreadable;

fn is_id(text: &str) -> bool {
    !text.is_empty() && text.bytes().all(|b| b.is_ascii_graphic())
}

/// `<home>/<local>`: a run, an attempt or an athanor.
pub fn encode(home: HomeId, local: &str) -> Result<String, Unwritable> {
    let wire = format!("{home}/{local}");
    (is_id(local) && wire.len() <= MAX_VALUE_BYTES)
        .then_some(wire)
        .ok_or(Unwritable)
}

/// The home and local id `encode` wrote.
pub fn decode(wire: &str) -> Result<(HomeId, &str), Unreadable> {
    if wire.len() > MAX_VALUE_BYTES {
        return Err(Unreadable);
    }
    split(wire)
        .filter(|(_, local)| is_id(local))
        .ok_or(Unreadable)
}

fn split(wire: &str) -> Option<(HomeId, &str)> {
    let (home, local) = wire.split_once('/')?;
    HomeId::parse(home).ok().map(|home| (home, local))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{text, vectors};

    #[test]
    fn instance_wire() {
        let vectors = vectors("instance_wire");
        vectors.assert_sections(
            &[
                "instances",
                "encode",
                "over_bound",
                "decode_refused",
                "assignments",
            ],
            // How Locus names a home's kept folders on its own disk.
            &["encode_home", "home_over_bound", "decode_home_refused"],
        );
        for home in vectors.texts("instances") {
            assert!(HomeId::parse(home).is_ok(), "{home}");
        }
        let home = |case: &serde_json::Value| HomeId::parse(text(&case["instance"])).unwrap();
        for case in vectors.cases("encode") {
            let (local, wire) = (text(&case["local"]), text(&case["wire"]));
            assert_eq!(
                encode(home(case), local).as_deref(),
                Ok(wire),
                "{}",
                case["name"]
            );
            assert_eq!(decode(wire), Ok((home(case), local)), "{}", case["name"]);
        }
        for section in ["over_bound", "decode_refused"] {
            for case in vectors.cases(section) {
                assert_eq!(
                    decode(text(&case["wire"])),
                    Err(Unreadable),
                    "{}",
                    case["name"]
                );
            }
        }
    }

    #[test]
    fn an_assignment_names_one_home() {
        let vectors = vectors("instance_wire");
        let homes = |ids: &serde_json::Value| -> Vec<HomeId> {
            let ids = ids.as_object().unwrap().values();
            let mut homes: Vec<_> = ids.map(|id| decode(text(id)).unwrap().0).collect();
            homes.sort_unstable();
            homes.dedup();
            homes
        };
        let assignments = vectors.section("assignments");
        let one = &assignments["one_cyfr"];
        assert_eq!(
            homes(&one["ids"]),
            [HomeId::parse(text(&one["instance"])).unwrap()]
        );
        for (name, local) in one["locals"].as_object().unwrap() {
            assert_eq!(decode(text(&one["ids"][name])).unwrap().1, text(local));
        }
        assert_eq!(homes(&assignments["two_cyfrs"]["ids"]).len(), 2);
    }

    #[test]
    fn an_id_past_the_bound_is_not_written() {
        let home = HomeId::parse("abcdefghijklmnop").unwrap();
        assert!(encode(home, &"x".repeat(239)).is_ok());
        for local in ["", "a b", &"x".repeat(240)] {
            assert_eq!(encode(home, local), Err(Unwritable));
        }
    }
}
