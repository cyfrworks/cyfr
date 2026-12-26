// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home's own socket tells, and how a home's operator is told of it.

use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::PathBuf;

use prima::task::Tasks as _;
use tokio::runtime::Handle;

use super::*;
use crate::description::tests::{described, least};
use crate::scope::Policy;

/// A folder of a test's own, gone when this is.
struct Place(PathBuf);

impl Place {
    fn new(name: &str) -> Self {
        let name = format!("cyfrd-admin-{name}-{}", std::process::id());
        let place = std::env::temp_dir().join(name);
        std::fs::create_dir(&place).unwrap();
        Self(place)
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

async fn asked(at: &Path, what: &[u8]) -> String {
    let mut stream = UnixStream::connect(at).await.unwrap();
    stream.write_all(what).await.unwrap();
    let mut told = String::new();
    // One who asks for more than it reads is hung up on.
    let _ = stream.read_to_string(&mut told).await;
    told
}

#[tokio::test]
async fn a_home_tells_its_own_user_where_it_is_at_and_what_goes_on() {
    let place = Place::new("tells");
    let at = place.0.join("admin.sock");
    let opening = arca::testkit::opening(&arca::testkit::clock());
    let root = Scope::root(Handle::current());
    let domains = root.child("domains", Policy::Never);
    for _ in 0..3 {
        domains.effect("call", Box::pin(std::future::pending()));
    }
    let view = Arc::new(View::new(opening.store.clone(), root.clone()));
    let socket = Socket::bind(&at).ok().unwrap();
    let mode = std::fs::metadata(&at).unwrap();
    assert_eq!(mode.permissions().mode() & 0o777, 0o600);
    assert_eq!(mode.uid(), geteuid().as_raw());
    let tells = view.clone();
    root.effect(
        "admin",
        Box::pin(async { match socket.serve(tells).await {} }),
    );

    let activation = opening.store.activation().to_string();
    let as_said = |state: &str| {
        let state = json!({ "state": state, "activation": activation, "generation": 1 });
        state.to_string()
    };
    assert_eq!(asked(&at, b"roster\n").await, as_said("opening"));
    view.comes_to(State::Open);
    // One that says nothing keeps the next waiting for so long, and no longer.
    let silent = UnixStream::connect(&at).await.unwrap();
    assert_eq!(asked(&at, b"roster\n").await, as_said("open"));
    drop(silent);
    view.comes_to(State::Closing);
    assert_eq!(asked(&at, b"roster\n").await, as_said("closing"));

    let told: Value = serde_json::from_str(&asked(&at, b"dump\n").await).unwrap();
    let expected = json!({ "domains.call": 3, "admin": 1 });
    assert_eq!(told["scopes"], expected);
    assert_eq!(
        (&told["state"], &told["depleted"]),
        (&json!("closing"), &json!(false))
    );
    assert_eq!(told["at"], "2026-09-13T13:14:09Z");
    // Nothing else is anything it is asked, and it goes on.
    for unknown in [&b"\n"[..], b"erase\n", b"roster of others\n", &[0xff; 64]] {
        assert_eq!(asked(&at, unknown).await, "");
    }
    assert_eq!(asked(&at, b"roster\n").await, as_said("closing"));
}

#[test]
fn a_time_is_written_as_the_calendar_has_it() {
    for (at, text) in [
        (0, "1970-01-01T00:00:00Z"),
        (951_782_399_999, "2000-02-28T23:59:59Z"),
        (951_782_400_000, "2000-02-29T00:00:00Z"),
        (951_868_800_000, "2000-03-01T00:00:00Z"),
        (1_735_689_599_000, "2024-12-31T23:59:59Z"),
        (1_789_305_249_602, "2026-09-13T13:14:09Z"),
        (4_107_542_400_000, "2100-03-01T00:00:00Z"),
    ] {
        assert_eq!(utc(WallTime(at)), text);
    }
}

#[test]
fn a_browser_finds_a_home_by_the_name_of_whoever_is_before_it() {
    let of = |listeners: Value, proxied: bool| {
        let mut whole = least();
        whole["listeners"] = listeners;
        if proxied {
            whole["trusted_proxies"] = json!(["127.0.0.1"]);
        }
        front(&described(&whole).unwrap_or_else(|why| panic!("{why}")))
    };
    let loopback = json!({ "bind": "127.0.0.1:4000", "hosts": ["localhost", "127.0.0.1"] });
    let home = json!({ "fd": 4, "hosts": ["home-01.example"] });
    let proxy = json!({ "bind": "127.0.0.1:4001", "hosts": ["home.example"] });
    let tunnel = json!({ "socket": "/run/cyfr-link/a.sock", "hosts": ["h-a.localhost"] });
    let found = |text: &str| Some(text.to_owned());
    let local = json!({ "loopback": loopback });
    assert_eq!(of(local, false), found("http://localhost:4000"));
    let plain = json!({ "loopback": { "bind": "127.0.0.1:80", "hosts": ["localhost"] } });
    assert_eq!(of(plain, false), found("http://localhost"));
    let hosted = json!({ "loopback": loopback, "home": home });
    assert_eq!(of(hosted, false), found("https://home-01.example"));
    let proxied = json!({ "loopback": loopback, "proxy": proxy });
    assert_eq!(of(proxied, true), found("https://home.example"));
    assert_eq!(of(json!({ "tunnel": tunnel }), false), None);
}
