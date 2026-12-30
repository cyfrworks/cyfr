// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One role of a Locus as it answers for what it counted.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Lane, Store, StoreError};
use prima::digest::Digest;
use prima::json::{self, Value, object};
use prima::locus::envelope::{self, AUTH_HEADER};
use prima::locus::instance;
use prima::locus::pool::HolderKind;
use prima::locus::worker::Root;
use prima::mac::{Key, Unverified};
use prima::{AthanorId, HomeId, PersonId};
use sanctum::testing::athanor_of;
use tokio::io::BufReader;
use tokio::net::TcpListener;

use super::homes::{Homes, Unheard, heard};
use super::http::{read_head, write_answer};
use super::runtime::{Pair, Runtime};
use super::worker::{BOOT, SERVICE};
use crate::core::usage::Use;
use crate::locus::http::read_exactly;
use crate::locus::pool::{MAX_COUNTERS, ROUTE, Role, VERSION};
use crate::locus::stream::Asked;
use crate::locus::{At, LocusClient, now_ms};
use crate::{LocusEndpoint, Opus};

/// The most bytes a request's body spans.
const MAX_REQUEST_BYTES: usize = 1_024;

/// Whose a counter is, and of what.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Of {
    /// As the wire writes an athanor (`Of::one`). None for what is nobody's,
    /// which every home hears of.
    pub athanor: Option<String>,
    /// Since 1970-01-01.
    pub day: u64,
    pub kind: HolderKind,
    pub subject: Option<String>,
}

impl Of {
    /// The work of `kind` of `athanor` of `home`, on `day`.
    pub fn one(home: HomeId, athanor: AthanorId, day: u64, kind: HolderKind) -> Self {
        Self {
            athanor: Some(format!("{home}/{athanor}")),
            day,
            kind,
            subject: None,
        }
    }

    /// The same, of the program the backends service knows as `server`.
    pub fn of(self, server: &str) -> Self {
        let subject = Some(server.to_owned());
        Self { subject, ..self }
    }
}

#[derive(Default)]
struct Counted {
    /// How often it started, which its boot is named for.
    starts: u32,
    rev: u64,
    /// Each counter, at the number its last change took.
    held: Vec<(u64, Of, u64)>,
    /// The change each request it read was after.
    asked: Vec<u64>,
    /// It starts again once it has answered so often.
    restarts_after: Option<usize>,
    silent: bool,
    leaks: bool,
}

/// What one role counted. It takes what is signed for that role, and answers
/// the home that signed it a page of its counters. Clones are the same one.
///
/// A role that listens answers for it there. Of one by itself a home reads as
/// a test says (`read_by`), and at no other time.
#[derive(Clone)]
pub struct Pool {
    role: Role,
    homes: Homes,
    counted: Arc<Mutex<Counted>>,
}

/// The home of `opus` has the athanor of `person`, as the record says that a
/// home is owed of each one it makes: whom a test's Gate lets in is in no
/// row.
pub async fn has(opus: &Opus, person: PersonId) -> Result<(), StoreError> {
    let store = opus.sanctum.store();
    let written = store.write(Lane::Normal, move |tx| {
        crate::usage::counts(&tx.home(), athanor_of(person), person)
    });
    written.await
}

/// The work of `of`, which is `person`'s, came to `amount` on `day`, in the
/// rows of a home that has that athanor from now, as though the backends
/// service had counted it.
pub async fn uses(
    store: &Store,
    (of, person): (AthanorId, PersonId),
    day: u64,
    (kind, subject): (HolderKind, &str),
    amount: u64,
) -> Result<(), StoreError> {
    let used = Use {
        athanor: of,
        day,
        kind,
        subject: subject.to_owned(),
        amount,
    };
    let written = store.write(Lane::Normal, move |tx| {
        crate::usage::counts(&tx.home(), of, person)?;
        crate::usage::writes(&tx.home(), Role::Backends, "a", [used])
    });
    written.await
}

/// One turn of `opus` reading on what each role of its Locus counted.
pub async fn reads(opus: &Opus) {
    opus.usage().poll(None, &opus.locus.reporters()).await;
}

/// The key a home's requests to `role` are signed with, as the role makes it
/// of the one it was given of that home's `root`.
fn pool_key(role: Role, root: &Root) -> Option<Key> {
    match role {
        Role::Runtime => None,
        Role::Builds => role.key(&root.builds_key()),
        Role::Backends => role.key(&root.backends_key()),
    }
}

impl Pool {
    pub fn runtime(homes: Homes) -> Self {
        Self::of(Role::Runtime, homes)
    }

    pub fn builds(homes: Homes) -> Self {
        Self::of(Role::Builds, homes)
    }

    pub fn backends(homes: Homes) -> Self {
        Self::of(Role::Backends, homes)
    }

    fn of(role: Role, homes: Homes) -> Self {
        Self {
            role,
            homes,
            counted: Arc::default(),
        }
    }

    fn counted(&self) -> MutexGuard<'_, Counted> {
        self.counted.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The counter `of` says `mib_ms` now, all there was since this start.
    pub fn counts(&self, of: Of, mib_ms: u64) {
        let mut counted = self.counted();
        counted.rev += 1;
        let rev = counted.rev;
        counted.held.retain(|(_, held, _)| *held != of);
        counted.held.push((rev, of, mib_ms));
    }

    /// What counts here starts again, with no counter.
    pub fn restarts(&self) {
        self.counted().restart();
    }

    /// It does once it has answered `answers` more requests.
    pub fn restarts_after(&self, answers: usize) {
        self.counted().restarts_after = Some(answers);
    }

    /// Whether it says nothing of its counters.
    pub fn silent(&self, silent: bool) {
        self.counted().silent = silent;
    }

    /// Whether it tells each home of every other's too, as no Locus does.
    pub fn leaks(&self, leaks: bool) {
        self.counted().leaks = leaks;
    }

    /// The change each request it read was after, in their order.
    pub fn asked(&self) -> Vec<u64> {
        self.counted().asked.clone()
    }

    /// One turn of `opus` reading on what this role counted, answered here.
    pub async fn read_by(&self, opus: &Opus) {
        let home = opus.sanctum.store().home();
        let listener = TcpListener::bind("127.0.0.1:0").await;
        let listener = listener.expect("a loopback port is free");
        let at = listener.local_addr().expect("a listener has an address");
        let endpoint = LocusEndpoint {
            dial: Arc::new(Runtime::nowhere()),
            service: SERVICE.to_owned(),
            root: self.homes.root(home),
            builds: Some(at.to_string()),
            backends: Some(at.to_string()),
        };
        let locus = LocusClient::new(home, Some(endpoint));
        let asked = self.clone();
        let pair = Pair::new(drop, move |it| drop(answered(home, asked.clone(), it)));
        locus.is(At::On {
            line: pair.home.clone(),
            boot: BOOT.to_owned(),
        });
        let mut reporters = locus.reporters();
        reporters.retain(|(role, _)| *role == self.role);
        let usage = opus.usage();
        tokio::select! {
            () = usage.poll(None, &reporters) => {}
            () = self.serves(&listener) => {}
        }
    }

    /// Answers whoever asks at `listener`, one after the other.
    async fn serves(&self, listener: &TcpListener) {
        while let Ok((stream, _)) = listener.accept().await {
            let mut stream = BufReader::new(stream);
            let Ok(Some(head)) = read_head(&mut stream).await else {
                continue;
            };
            let length = head.body_bytes().unwrap_or_default();
            let Ok(body) = read_exactly(&mut stream, length).await else {
                continue;
            };
            let there = head.method == "POST" && head.path == ROUTE;
            let (status, answer) = if there {
                self.answers(head.header(AUTH_HEADER), &body)
            } else {
                refused(404, "not_found")
            };
            let body = answer.as_bytes();
            let _ = write_answer(&mut stream, status, "application/json", body).await;
        }
    }

    /// What a request posted to its route is answered, and its status.
    pub(crate) fn answers(&self, header: Option<&str>, body: &[u8]) -> (u16, String) {
        let held = |home| {
            let key = pool_key(self.role, &self.homes.known(home)?.root());
            key.ok_or(Unheard::UnknownHome)
        };
        let mut counted = self.counted();
        counted.answer(self.role, header, body, now_ms(), held)
    }

    /// What `home` is answered that asks `body` over its stream.
    pub(crate) fn tells(&self, home: HomeId, body: &[u8]) -> (u16, String) {
        self.counted().tell(home, body)
    }
}

/// Answers what `home` asks the runtime over its stream.
#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
fn answered(home: HomeId, pool: Pool, asked: Asked) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let Asked { open, mut exchange } = asked;
        assert_eq!((open.op.as_str(), open.header), ("pool", None));
        let Some(body) = exchange.whole(MAX_REQUEST_BYTES).await else {
            return;
        };
        let (status, answer) = pool.tells(home, &body);
        exchange.answers(status, Some(answer.len()));
        let _ = exchange.sends(answer.into_bytes()).await;
    })
}

fn refused(status: u16, error: &str) -> (u16, String) {
    let none = json::Members::new();
    (status, envelope::write_error(error, &none))
}

/// The home a request to `role` is of, and what its header says its body
/// hashes to, once that home signed it at about `now` with the key `held`
/// answers for it.
fn verified(
    role: Role,
    header: &str,
    now: u64,
    held: impl FnOnce(HomeId) -> Result<Key, Unheard>,
) -> Result<(HomeId, Digest), Unheard> {
    let envelope = role.envelope().ok_or(Unverified::Malformed)?;
    let (home, read) = heard(envelope, header, now, held)?;
    Ok((home, read.body()))
}

/// The status and the name a header is refused by.
const fn unheard(why: Unheard) -> (u16, &'static str) {
    match why {
        Unheard::Unverified(why) => (401, why.name()),
        Unheard::UnknownHome => (401, "unknown_home"),
        Unheard::Unsaid => (503, "unavailable"),
    }
}

/// The change a request's body asks after. Its version is read first.
fn asked_after(body: &[u8]) -> Result<u64, &'static str> {
    let Ok(Value::Object(members)) = json::read_carried(body, json::MAX_VALUES) else {
        return Err("malformed");
    };
    if members.get("v").and_then(Value::as_integer) != Some(VERSION) {
        return Err("version");
    }
    let after = members.get("after").and_then(Value::as_integer);
    after.filter(|_| members.len() == 2).ok_or("malformed")
}

/// `day` as the wire writes it.
fn written(day: u64) -> String {
    let of = |year: u64, years| year.is_multiple_of(years);
    let leap = |year| of(year, 4) && (!of(year, 100) || of(year, 400));
    let (mut year, mut left) = (1970, day);
    while left >= 365 + u64::from(leap(year)) {
        left -= 365 + u64::from(leap(year));
        year += 1;
    }
    let february = 28 + u64::from(leap(year));
    let long = [31, february, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    let mut month = 1;
    for days in long {
        if left < days {
            break;
        }
        left -= days;
        month += 1;
    }
    format!("{year:04}-{month:02}-{:02}", left + 1)
}

impl Counted {
    fn restart(&mut self) {
        self.starts += 1;
        (self.rev, self.held) = (0, Vec::new());
    }

    /// What a request to `role` is answered at `now`, and its status, where
    /// `held` is the key each home's are signed with.
    fn answer(
        &mut self,
        role: Role,
        header: Option<&str>,
        body: &[u8],
        now: u64,
        held: impl FnOnce(HomeId) -> Result<Key, Unheard>,
    ) -> (u16, String) {
        let (home, over) = match verified(role, header.unwrap_or_default(), now, held) {
            Ok(read) => read,
            Err(why) => {
                let (status, name) = unheard(why);
                return refused(status, name);
            }
        };
        if body.len() > MAX_REQUEST_BYTES {
            return refused(413, "malformed");
        }
        if over != Digest::of(body) {
            return refused(401, Unverified::BadMac.name());
        }
        self.tell(home, body)
    }

    /// What `home` is answered that sent `body`.
    fn tell(&mut self, home: HomeId, body: &[u8]) -> (u16, String) {
        let after = match asked_after(body) {
            Ok(after) => after,
            Err("version") => return refused(400, "unknown_version"),
            Err(why) => return refused(400, why),
        };
        self.asked.push(after);
        if self.silent {
            return refused(503, "unavailable");
        }
        let answer = self.report(home, after);
        match &mut self.restarts_after {
            Some(1) => {
                self.restarts_after = None;
                self.restart();
            }
            Some(left) => *left -= 1,
            None => {}
        }
        (200, answer)
    }

    /// The page of the counters of `home` and of nobody that goes on after
    /// the change `after`. Every other home's are left out of it.
    fn report(&self, home: HomeId, after: u64) -> String {
        let of = |(rev, of, _): &&(u64, Of, u64)| {
            let its = |athanor: &str| {
                self.leaks || instance::decode(athanor).is_ok_and(|(of, _)| of == home)
            };
            *rev > after && of.athanor.as_deref().is_none_or(its)
        };
        let mut changed: Vec<_> = self.held.iter().filter(of).collect();
        changed.sort_by_key(|held| held.0);
        let more = changed.len() > MAX_COUNTERS;
        changed.truncate(MAX_COUNTERS);
        let counter = |(rev, of, mib_ms): &&(u64, Of, u64)| {
            let Value::Object(mut counter) = object([
                ("rev", (*rev).into()),
                ("day", written(of.day).as_str().into()),
                ("kind", of.kind.name().into()),
                ("mib_ms", (*mib_ms).into()),
                ("bytes", 0.into()),
                ("measured_ms", 0.into()),
                ("cpu_ms", 0.into()),
                ("peak_bytes", 0.into()),
                ("cap", 0.into()),
                ("machine", 0.into()),
                ("either", 0.into()),
            ]) else {
                return Value::Null;
            };
            for (name, value) in [("athanor", &of.athanor), ("subject", &of.subject)] {
                if let Some(value) = value {
                    counter.insert(name.to_owned(), value.as_str().into());
                }
            }
            Value::Object(counter)
        };
        let mut report = object([
            ("boot", format!("{:032x}", self.starts).as_str().into()),
            ("budget", 0.into()),
            ("work", 0.into()),
            ("floor", 0.into()),
            ("used", 0.into()),
            ("wall", "lacking".into()),
            (
                "counters",
                Value::List(changed.iter().map(counter).collect()),
            ),
        ]);
        if let (Value::Object(report), Some(last)) = (&mut report, changed.last())
            && more
        {
            report.insert("next".to_owned(), last.0.into());
        }
        json::write(&object([("v", VERSION.into()), ("report", report)]))
    }
}

/// The members of `wire` in `locus_pool.json` that say how a Locus reads
/// what it is asked: a home has no part in them, and the role a test plays is
/// held to them here.
#[cfg(test)]
pub(crate) const READ: [&str; 7] = [
    "body_checks",
    "headers",
    "listener",
    "max_request_bytes",
    "request_bodies",
    "verify",
    "window_ms",
];

#[cfg(test)]
mod tests {
    use prima::Secret;
    use prima::mac::Field;
    use prima::testkit::{cases, integer, text, unhex, vectors};

    use super::*;
    use crate::locus::pool::read;

    /// The home the file's headers name.
    const HOME: &str = "abcdefghijklmnop";

    type Json = serde_json::Value;

    fn wire() -> &'static Json {
        vectors("locus_pool").section("wire")
    }

    /// The builds role's key, which the vector's headers are signed with.
    fn key() -> Key {
        let service = &wire()["services"]["builds"];
        Secret::new(unhex(&service["pool_key_hex"]).try_into().unwrap())
    }

    fn named(case: &Json) -> Result<String, &str> {
        match case["error"].as_str() {
            Some(error) => Err(error),
            None => Ok(text(&case["body_hash"]).to_owned()),
        }
    }

    #[test]
    fn locus_pool_wire_headers() {
        let headers = wire()["headers"].as_object().unwrap();
        assert_eq!(headers.len(), 2);
        let [accepted, refused] = ["accepted", "refused"].map(|name| cases(&headers[name]));
        let verify = cases(&wire()["verify"]);
        assert!(accepted.iter().all(|case| named(case).is_ok()));
        assert!(refused.iter().all(|case| named(case).is_err()));
        for case in [accepted, refused, verify].concat() {
            let now = integer(&case["now"]);
            let read = verified(Role::Builds, text(&case["header"]), now, |_| Ok(key()));
            let read = read.map(|(home, over)| {
                assert_eq!(home.as_str(), HOME);
                over.hex()
            });
            let read = read.map_err(|why| unheard(why).1);
            assert_eq!(read, named(&case), "{}", case["why"]);
        }
        assert_eq!(integer(&wire()["window_ms"]), prima::mac::WINDOW_MS);
    }

    #[test]
    fn locus_pool_wire_bodies() {
        for case in cases(&wire()["body_checks"]) {
            let is = Digest::of(text(&case["body"]).as_bytes()).hex() == text(&case["body_hash"]);
            assert_eq!(Some(is), case["ok"].as_bool(), "{}", case["why"]);
        }
        for case in cases(&wire()["request_bodies"]) {
            let asked = match case["error"].as_str() {
                Some(error) => Err(error),
                None => Ok(integer(&case["after"])),
            };
            let read = asked_after(text(&case["body"]).as_bytes());
            assert_eq!(read, asked, "{}", case["why"]);
        }
        assert_eq!(
            integer(&wire()["max_request_bytes"]),
            MAX_REQUEST_BYTES as u64
        );
    }

    /// Each request is answered at the status, and refused by the name, a
    /// role answers it with, and a home reads a report from the one that has
    /// one. When a role reads a body and when it closes a connection is its
    /// own (`unread`, `closed`).
    #[test]
    fn locus_pool_wire_listener() {
        const NOW: u64 = 1_795_000_000_000;
        let role = Role::Backends;
        let [known, unknown, unsaid] = [1, 2, 3].map(|n| HomeId::mint([n; 10]));
        let homes = Homes::of([(known, [9; 32])]);
        homes.says_nothing_of(unsaid);
        let root = homes.root(known);
        let held = |home| Ok(pool_key(role, &homes.known(home)?.root()).unwrap());
        for case in cases(&wire()["listener"]) {
            let (why, body) = (&case["why"], text(&case["body"]).as_bytes());
            let by = |home: HomeId, role: Role, key: &Key, ts: u64, body: &[u8]| {
                let values = [Field::Text(home.as_str()), Field::Integer(ts)];
                Some(role.envelope()?.sign(key, &values, body).unwrap())
            };
            let signed = |role, key: &Key, ts, body: &[u8]| by(known, role, key, ts, body);
            let own = pool_key(role, &root).unwrap();
            let header = match text(&case["header"]) {
                "signed" => signed(role, &own, NOW, body),
                "unknown_home" => by(unknown, role, &own, NOW, body),
                "unsaid_home" => by(unsaid, role, &own, NOW, body),
                "none" => None,
                "text" => Some(text(&case["header_text"]).to_owned()),
                "late" => signed(role, &own, NOW - prima::mac::WINDOW_MS - 1, body),
                "other_service" => {
                    let other = Role::Builds;
                    signed(other, &pool_key(other, &root).unwrap(), NOW, body)
                }
                "given_key" => signed(role, &root.backends_key(), NOW, body),
                "other_body" => signed(role, &own, NOW, b"another"),
                other => panic!("{other}"),
            };
            let mut counted = Counted {
                silent: match text(&case["keeper"]) {
                    "answers" => false,
                    "refuses" | "gone" => true,
                    other => panic!("{other}"),
                },
                ..Counted::default()
            };
            let (status, answer) = counted.answer(role, header.as_deref(), body, NOW, held);
            assert_eq!(u64::from(status), integer(&case["status"]), "{why}");
            match case["error"].as_str() {
                Some(error) => {
                    assert_eq!(answer, refused(status, error).1, "{why}");
                    assert_eq!(read(status, answer.as_bytes()), None, "{why}");
                }
                None => {
                    assert!(read(status, answer.as_bytes()).is_some(), "{why}");
                    let theirs = text(&case["answer"]).as_bytes();
                    assert!(read(status, theirs).is_some(), "{why}");
                }
            }
        }
    }

    #[test]
    fn a_day_is_written_as_the_one_it_is() {
        for (day, text) in [
            (0, "1970-01-01"),
            (58, "1970-02-28"),
            (59, "1970-03-01"),
            (789, "1972-02-29"),
            (11_016, "2000-02-29"),
            (20_784, "2026-11-27"),
            (20_818, "2026-12-31"),
        ] {
            assert_eq!(written(day), text);
        }
    }
}
