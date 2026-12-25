// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every route, and how a request to it is admitted: by an entry decided
//! before the Gate, or by a door whose messages each name an operation.
//! `contracts/admission.json` says the same, and a test holds the two
//! together.

use hyper::Method;
use prima::AdmissionEntry;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Verb {
    Get,
    Post,
}

impl Verb {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Get => "GET",
            Self::Post => "POST",
        }
    }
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

impl Route {
    /// Whether what it serves is shown in a sandboxed frame of the kernel's.
    /// Nothing else opens inside another page.
    pub fn opens_in_a_frame(&self) -> bool {
        self.path.starts_with("/_app/") || self.path.starts_with("/_t/")
    }

    /// What `path` has where this route's names stand, in order, or none
    /// when it is not one of its paths.
    fn holds<'p>(&self, path: &'p str) -> Option<Vec<&'p str>> {
        let (mut held, mut rest) = (Vec::new(), path);
        let mut pattern = self.path;
        while let Some((before, named)) = pattern.split_once(['<', '*']) {
            rest = rest.strip_prefix(before)?;
            let Some((_, after)) = named.split_once('>') else {
                // The last `*`.
                return (!rest.is_empty()).then(|| {
                    held.push(rest);
                    held
                });
            };
            // One segment, as far as what follows the name in it.
            let segment = rest.split('/').next().unwrap_or_default();
            let suffix = after.split(['/', '<', '*']).next().unwrap_or_default();
            let name = segment.strip_suffix(suffix)?;
            if name.is_empty() {
                return None;
            }
            held.push(name);
            rest = &rest[name.len()..];
            pattern = after;
        }
        (rest == pattern).then_some(held)
    }
}

/// Which route a request is for.
#[derive(Debug, PartialEq, Eq)]
pub enum Found<'p> {
    /// It, and what the path has where its names stand.
    Route(&'static Route, Vec<&'p str>),
    /// The path is one that answers another verb: that one.
    OtherVerb(&'static str),
    None,
}

pub fn find<'p>(method: &Method, path: &'p str) -> Found<'p> {
    let mut other = Found::None;
    for route in &ROUTES {
        if let Some(held) = route.holds(path) {
            if method.as_str() == route.verb.name() {
                return Found::Route(route, held);
            }
            other = Found::OtherVerb(route.verb.name());
        }
    }
    other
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

pub static ROUTES: [Route; 9] = [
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
        let spelled = |route: &Route| format!("{} {}", route.verb.name(), route.path);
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
    fn a_request_finds_the_one_route_its_path_is_of() {
        let found = |path| match find(&Method::GET, path) {
            Found::Route(route, held) => Some((route.path, held)),
            Found::OtherVerb(_) | Found::None => None,
        };
        for (path, route, held) in [
            ("/", "/", vec![]),
            ("/login", "/login", vec![]),
            ("/_k/ab12.js", "/_k/<hash>.js", vec!["ab12"]),
            ("/_app/ab/app.js", "/_app/<hash>/*", vec!["ab", "app.js"]),
            ("/_app/ab/a/b.js", "/_app/<hash>/*", vec!["ab", "a/b.js"]),
            (
                "/_t/frm_1/x.css",
                "/_t/<frame_id>/*",
                vec!["frm_1", "x.css"],
            ),
            ("/sync", "/sync", vec![]),
        ] {
            assert_eq!(found(path), Some((route, held)), "{path}");
        }
        for path in [
            "",
            "//",
            "/login/",
            "/logins",
            "/_k/.js",
            "/_k/ab12",
            "/_k/a/b.js",
            "/_app/ab",
            "/_app/ab/",
            "/_app//app.js",
            "/_t/",
            "/sync/x",
            "/host/v1/attach",
        ] {
            assert_eq!(find(&Method::GET, path), Found::None, "{path}");
        }
        let call = find(&Method::POST, "/api/v2/call/message.send");
        assert!(matches!(call, Found::Route(_, held) if held == ["message.send"]));
        assert_eq!(find(&Method::GET, "/mcp"), Found::OtherVerb("POST"));
        assert_eq!(find(&Method::HEAD, "/"), Found::OtherVerb("GET"));
    }

    #[test]
    fn only_the_two_lower_rings_open_in_a_frame() {
        let framed = ROUTES.iter().filter(|route| route.opens_in_a_frame());
        let paths: Vec<_> = framed.map(|route| route.path).collect();
        assert_eq!(paths, ["/_app/<hash>/*", "/_t/<frame_id>/*"]);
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
