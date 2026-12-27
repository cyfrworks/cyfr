// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every route, and how a request to it is admitted: by an entry decided
//! before the Gate, or by a door whose messages each name an operation.
//! `contracts/admission.json` says the same, and a test holds the two
//! together.

use hyper::Method;
use prima::{AdmissionEntry, Ingress};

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
    /// The one WebSocket.
    Sync,
}

impl Door {
    /// What comes in by it, as the contract says.
    pub const fn serves(self) -> &'static str {
        match self {
            Self::Call => "one operation",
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

    /// The one listener it answers on, or none for every one.
    pub const fn listener(&self) -> Option<Ingress> {
        match self.admission {
            Admission::Entry(AdmissionEntry::LinkAdmit) => Some(Ingress::Tunnel),
            Admission::Entry(AdmissionEntry::Telemetry) => Some(Ingress::Loopback),
            Admission::Entry(_) | Admission::Door(_) => None,
        }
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
    /// The path is one that answers other verbs: those.
    OtherVerb(&'static str),
    None,
}

/// The route a request that came in by `ingress` is for. One that answers
/// on another listener alone is none here.
pub fn find<'p>(ingress: Ingress, method: &Method, path: &'p str) -> Found<'p> {
    let (mut gets, mut posts) = (false, false);
    for route in &ROUTES {
        if route.listener().is_some_and(|only| only != ingress) {
            continue;
        }
        if let Some(held) = route.holds(path) {
            if method.as_str() == route.verb.name() {
                return Found::Route(route, held);
            }
            match route.verb {
                Verb::Get => gets = true,
                Verb::Post => posts = true,
            }
        }
    }
    match (gets, posts) {
        (true, true) => Found::OtherVerb("GET, POST"),
        (true, false) => Found::OtherVerb("GET"),
        (false, true) => Found::OtherVerb("POST"),
        (false, false) => Found::None,
    }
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

pub static ROUTES: [Route; 24] = [
    entry(Verb::Get, "/", AdmissionEntry::ShellAssets),
    entry(Verb::Get, "/login", AdmissionEntry::ShellAssets),
    entry(Verb::Get, "/setup", AdmissionEntry::ShellAssets),
    entry(Verb::Get, "/invite", AdmissionEntry::ShellAssets),
    entry(Verb::Get, "/_k/<hash>.js", AdmissionEntry::ShellAssets),
    entry(Verb::Get, "/_app/<hash>/*", AdmissionEntry::ShellAssets),
    entry(Verb::Post, "/auth/sign-in", AdmissionEntry::SignIn),
    entry(Verb::Post, "/auth/setup", AdmissionEntry::Setup),
    entry(Verb::Post, "/auth/invite", AdmissionEntry::Invite),
    entry(
        Verb::Get,
        "/auth/device/complete",
        AdmissionEntry::DeviceUnlock,
    ),
    entry(
        Verb::Post,
        "/auth/device/complete",
        AdmissionEntry::DeviceUnlock,
    ),
    entry(
        Verb::Get,
        "/device/websocket",
        AdmissionEntry::DeviceChannel,
    ),
    entry(Verb::Get, "/_t/<frame_id>/*", AdmissionEntry::FrameAssets),
    entry(
        Verb::Get,
        "/auth/oauth/callback",
        AdmissionEntry::OAuthCallback,
    ),
    entry(
        Verb::Post,
        "/auth/oauth/callback",
        AdmissionEntry::OAuthCallback,
    ),
    entry(
        Verb::Post,
        "/hooks/<slug>",
        AdmissionEntry::WebhookSignature,
    ),
    entry(
        Verb::Get,
        "/chat/<platform>/<channel_id>",
        AdmissionEntry::ChatSignature,
    ),
    entry(
        Verb::Post,
        "/chat/<platform>/<channel_id>",
        AdmissionEntry::ChatSignature,
    ),
    entry(Verb::Get, "/link/control", AdmissionEntry::LinkAdmit),
    entry(Verb::Get, "/api/health", AdmissionEntry::Health),
    entry(Verb::Get, "/api/health/ready", AdmissionEntry::Health),
    entry(Verb::Get, "/api/health/metrics", AdmissionEntry::Telemetry),
    door(Verb::Post, "/api/v2/call/<name>", Door::Call),
    door(Verb::Get, "/sync", Door::Sync),
];

/// The entry a request reaches by no route: a chat's message from someone
/// paired with nobody comes in as any other of its platform's does.
pub const ROUTELESS: [AdmissionEntry; 1] = [AdmissionEntry::ChannelPairing];

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use prima::testkit::contracts_json;

    use super::*;

    const LISTENERS: [Ingress; 4] = [
        Ingress::Loopback,
        Ingress::Proxy,
        Ingress::Tunnel,
        Ingress::HomeSocket,
    ];

    /// What the contract calls a listener.
    fn named(ingress: Ingress) -> &'static str {
        match ingress {
            Ingress::Loopback => "loopback",
            Ingress::Proxy => "proxy",
            Ingress::Tunnel => "tunnel",
            Ingress::HomeSocket => "home_socket",
        }
    }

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
            let listeners = entry["ingress"].as_array().map(|only| {
                let only: Vec<_> = only.iter().map(|it| it.as_str().unwrap()).collect();
                assert_eq!(only.len(), 1, "{name}");
                only[0].to_owned()
            });
            held.extend(routes.iter().map(|it| {
                let route = it.as_str().unwrap().to_owned();
                (route, name.to_owned(), listeners.clone())
            }));
        }
        for door in table["doors"].as_array().unwrap() {
            held.insert((
                door["route"].as_str().unwrap().to_owned(),
                door["serves"].as_str().unwrap().to_owned(),
                None,
            ));
        }
        let ours: BTreeSet<_> = ROUTES
            .iter()
            .map(|route| {
                let only = route.listener().map(|only| named(only).to_owned());
                match route.admission {
                    Admission::Entry(entry) => (spelled(route), entry.name().to_owned(), only),
                    Admission::Door(door) => (spelled(route), door.serves().to_owned(), only),
                }
            })
            .collect();
        assert_eq!(ours, held);
        assert_eq!(ours.len(), ROUTES.len());
    }

    #[test]
    fn a_request_finds_the_one_route_its_path_is_of() {
        let found = |path| match find(Ingress::Loopback, &Method::GET, path) {
            Found::Route(route, held) => Some((route.path, held)),
            Found::OtherVerb(_) | Found::None => None,
        };
        for (path, route, held) in [
            ("/", "/", vec![]),
            ("/login", "/login", vec![]),
            ("/setup", "/setup", vec![]),
            ("/invite", "/invite", vec![]),
            ("/_k/ab12.js", "/_k/<hash>.js", vec!["ab12"]),
            ("/_app/ab/app.js", "/_app/<hash>/*", vec!["ab", "app.js"]),
            ("/_app/ab/a/b.js", "/_app/<hash>/*", vec!["ab", "a/b.js"]),
            (
                "/_t/frm_1/x.css",
                "/_t/<frame_id>/*",
                vec!["frm_1", "x.css"],
            ),
            ("/auth/device/complete", "/auth/device/complete", vec![]),
            ("/auth/oauth/callback", "/auth/oauth/callback", vec![]),
            ("/device/websocket", "/device/websocket", vec![]),
            ("/api/health", "/api/health", vec![]),
            ("/api/health/ready", "/api/health/ready", vec![]),
            ("/api/health/metrics", "/api/health/metrics", vec![]),
            ("/sync", "/sync", vec![]),
        ] {
            assert_eq!(found(path), Some((route, held)), "{path}");
        }
        for path in [
            "",
            "//",
            "/login/",
            "/logins",
            "/setup/x",
            "/_k/.js",
            "/_k/ab12",
            "/_k/a/b.js",
            "/_app/ab",
            "/_app/ab/",
            "/_app//app.js",
            "/_t/",
            "/sync/x",
            "/host/v1/attach",
            "/hooks/",
            "/hooks/a/b",
            "/chat/telegram",
            "/chat/telegram/",
            "/chat//std_1",
            "/api/health/",
            "/mcp",
        ] {
            let nowhere = LISTENERS.map(|by| find(by, &Method::GET, path));
            assert_eq!(nowhere, [const { Found::None }; 4], "{path}");
            let nowhere = LISTENERS.map(|by| find(by, &Method::POST, path));
            assert_eq!(nowhere, [const { Found::None }; 4], "{path}");
        }
        let posted = |path| find(Ingress::Loopback, &Method::POST, path);
        let call = posted("/api/v2/call/message.send");
        assert!(matches!(call, Found::Route(_, held) if held == ["message.send"]));
        let hook = posted("/hooks/github-push");
        assert!(matches!(hook, Found::Route(_, held) if held == ["github-push"]));
        let push = posted("/chat/whatsapp/std_1");
        assert!(matches!(push, Found::Route(_, held) if held == ["whatsapp", "std_1"]));
        let got = |path| find(Ingress::Loopback, &Method::GET, path);
        assert_eq!(got("/api/v2/call/message.send"), Found::OtherVerb("POST"));
        assert_eq!(got("/auth/setup"), Found::OtherVerb("POST"));
        assert_eq!(posted("/setup"), Found::OtherVerb("GET"));
        let headed = |path| find(Ingress::Loopback, &Method::HEAD, path);
        assert_eq!(headed("/"), Found::OtherVerb("GET"));
        assert_eq!(
            headed("/auth/device/complete"),
            Found::OtherVerb("GET, POST")
        );
    }

    #[test]
    fn a_route_of_one_listener_is_none_on_any_other() {
        for (path, only) in [
            ("/link/control", Ingress::Tunnel),
            ("/api/health/metrics", Ingress::Loopback),
        ] {
            for by in LISTENERS {
                let found = find(by, &Method::GET, path);
                assert_eq!(matches!(found, Found::Route(..)), by == only, "{path}");
                // Nor does it say that it answers another verb there.
                let posted = find(by, &Method::POST, path) == Found::OtherVerb("GET");
                assert_eq!(posted, by == only, "{path}");
            }
        }
        let everywhere = ROUTES.iter().filter(|route| route.listener().is_none());
        assert_eq!(everywhere.count(), ROUTES.len() - 2);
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
        let named: BTreeSet<_> = routed
            .chain(ROUTELESS)
            .chain([opus::HOST_API])
            .map(AdmissionEntry::name)
            .collect();
        let all: BTreeSet<_> = AdmissionEntry::ALL.map(AdmissionEntry::name).into();
        assert_eq!(named, all);
    }

    /// A page that is only ever read is a kernel document: whatever a
    /// browser is held to there is held to where the document posts.
    #[test]
    fn what_a_browser_is_given_a_credential_by_is_posted() {
        for route in &ROUTES {
            let Admission::Entry(entry) = route.admission else {
                continue;
            };
            if entry.origin() == Some(prima::OriginRule::Browser) && route.verb == Verb::Get {
                let posted = find(Ingress::Loopback, &Method::POST, route.path);
                let same = matches!(
                    posted,
                    Found::Route(to, _) if to.admission == route.admission
                );
                assert!(same, "{}", route.path);
            }
        }
    }
}
