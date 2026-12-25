// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every route, and how a request to it is admitted: by an entry decided
//! before the Gate, or by a door whose messages each name an operation.
//! `contracts/admission.json` says the same, and a test holds the two
//! together.

use prima::AdmissionEntry;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Verb {
    Get,
    Post,
}

/// A way in for operations.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Door {
    /// One operation over HTTP.
    Call,
    /// One MCP message.
    Mcp,
    /// The one WebSocket.
    Sync,
}

impl Door {
    /// What comes in by it, as the contract says.
    pub const fn serves(self) -> &'static str {
        match self {
            Self::Call => "one operation",
            Self::Mcp => "one MCP message",
            Self::Sync => "the one WebSocket",
        }
    }
}

/// What admits a request. A route without one is no route.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Admission {
    Entry(AdmissionEntry),
    Door(Door),
}

/// One route. In its path `<name>` is one segment, and a last `*` is
/// everything after.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Route {
    pub verb: Verb,
    pub path: &'static str,
    pub admission: Admission,
}

const fn entry(verb: Verb, path: &'static str, entry: AdmissionEntry) -> Route {
    Route {
        verb,
        path,
        admission: Admission::Entry(entry),
    }
}

const fn door(verb: Verb, path: &'static str, door: Door) -> Route {
    Route {
        verb,
        path,
        admission: Admission::Door(door),
    }
}

pub const ROUTES: [Route; 9] = [
    entry(Verb::Get, "/", AdmissionEntry::ShellAssets),
    entry(Verb::Get, "/login", AdmissionEntry::ShellAssets),
    entry(Verb::Get, "/_k/<hash>.js", AdmissionEntry::ShellAssets),
    entry(Verb::Get, "/_app/<hash>/*", AdmissionEntry::ShellAssets),
    entry(Verb::Post, "/auth/sign-in", AdmissionEntry::SignIn),
    entry(Verb::Get, "/_t/<frame_id>/*", AdmissionEntry::FrameAssets),
    door(Verb::Post, "/api/v2/call/<name>", Door::Call),
    door(Verb::Post, "/mcp", Door::Mcp),
    door(Verb::Get, "/sync", Door::Sync),
];

/// The entries a request reaches by no route: a chat platform's messages
/// come in over the bridge's own connection.
pub const ROUTELESS: [AdmissionEntry; 2] = [
    AdmissionEntry::ChatSignature,
    AdmissionEntry::ChannelPairing,
];

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use prima::testkit::contracts_json;

    use super::*;

    #[test]
    fn the_routes_are_the_contracts_own() {
        let spelled = |route: &Route| {
            let verb = match route.verb {
                Verb::Get => "GET",
                Verb::Post => "POST",
            };
            format!("{verb} {}", route.path)
        };
        let table = contracts_json("admission.json");
        let mut held = BTreeSet::new();
        for entry in table["entries"].as_array().unwrap() {
            if entry["served_by"] != "emissary" {
                continue;
            }
            let name = entry["name"].as_str().unwrap();
            let routes = entry["routes"].as_array().unwrap();
            assert_eq!(
                ROUTELESS.iter().any(|it| it.name() == name),
                routes.is_empty(),
                "{name}"
            );
            held.extend(
                routes
                    .iter()
                    .map(|it| (it.as_str().unwrap().to_owned(), name.to_owned())),
            );
        }
        for door in table["doors"].as_array().unwrap() {
            held.insert((
                door["route"].as_str().unwrap().to_owned(),
                door["serves"].as_str().unwrap().to_owned(),
            ));
        }
        let ours: BTreeSet<_> = ROUTES
            .iter()
            .map(|route| match route.admission {
                Admission::Entry(entry) => (spelled(route), entry.name().to_owned()),
                Admission::Door(door) => (spelled(route), door.serves().to_owned()),
            })
            .collect();
        assert_eq!(ours, held);
        assert_eq!(ours.len(), ROUTES.len());
    }

    #[test]
    fn every_entry_is_someones() {
        let routed = ROUTES.iter().filter_map(|route| match route.admission {
            Admission::Entry(entry) => Some(entry),
            Admission::Door(_) => None,
        });
        let mut named: Vec<_> = routed.chain(ROUTELESS).chain([opus::HOST_API]).collect();
        named.dedup();
        assert_eq!(named.len(), AdmissionEntry::ALL.len());
        assert!(
            AdmissionEntry::ALL
                .iter()
                .all(|entry| named.contains(entry))
        );
    }
}
