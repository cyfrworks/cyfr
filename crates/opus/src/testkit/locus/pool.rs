// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One role of a Locus as it answers for what it counted.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Lane, Store, StoreError};
use prima::digest::Digest;
use prima::json::{self, Value, object};
use prima::locus::envelope::{self, AUTH_HEADER};
use prima::locus::pool::HolderKind;
use prima::mac::{Key, Unverified};
use prima::{AthanorId, HomeId, PersonId, Secret};
use sanctum::testing::athanor_of;
use tokio::io::BufReader;
use tokio::net::TcpListener;

use super::http::{read_head, write_answer};
use super::runtime::Pair;
use super::worker::BOOT;
use crate::Opus;
use crate::core::usage::Use;
use crate::locus::http::read_exactly;
use crate::locus::pool::{By, MAX_COUNTERS, ROUTE, Role, VERSION};
use crate::locus::stream::Asked;
use crate::locus::{At, LocusClient, now_ms};

/// The most bytes a request's body spans.
const MAX_REQUEST_BYTES: usize = 1_024;

/// Whose a counter is, and of what.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Of {
    /// As the wire writes an athanor (`Of::one`).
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
}

/// One role, on a listener of its own. It takes what is signed for it, and
/// answers a page of its counters. Clones are the same one.
///
/// It answers while a home reads it (`read_by`), and at no other time.
#[derive(Clone)]
pub struct Pool {
    role: Role,
    listener: Arc<TcpListener>,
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

/// What each role a test plays holds, as an operator gave it to both ends.
fn held() -> Key {
    Secret::new([9; 32])
}

impl Pool {
    pub async fn runtime() -> std::io::Result<Self> {
        Self::of(Role::Runtime).await
    }

    pub async fn builds() -> std::io::Result<Self> {
        Self::of(Role::Builds).await
    }

    pub async fn backends() -> std::io::Result<Self> {
        Self::of(Role::Backends).await
    }

    async fn of(role: Role) -> std::io::Result<Self> {
        Ok(Self {
            role,
            listener: Arc::new(TcpListener::bind("127.0.0.1:0").await?),
            counted: Arc::default(),
        })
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

    /// The change each request it read was after, in their order.
    pub fn asked(&self) -> Vec<u64> {
        self.counted().asked.clone()
    }

    /// One turn of `opus` reading on what this role counted, answered here.
    pub async fn read_by(&self, opus: &Opus) {
        let usage = opus.usage();
        if self.role == Role::Runtime {
            let counted = self.counted.clone();
            let pair = Pair::new(drop, move |asked| drop(tells(counted.clone(), asked)));
            let locus = LocusClient::new(None);
            locus.is(At::On {
                line: pair.home.clone(),
                boot: BOOT.to_owned(),
            });
            usage.poll(&[(self.role, By::Stream(&locus))]).await;
            return;
        }
        let Ok(at) = self.listener.local_addr() else {
            return;
        };
        let base = format!("http://{at}");
        let Some(key) = self.role.key(&held()) else {
            return;
        };
        let reporters = [(self.role, By::Http(&base, key))];
        tokio::select! {
            () = usage.poll(&reporters) => {}
            () = self.answers() => {}
        }
    }

    /// Answers whoever asks, one after the other.
    async fn answers(&self) {
        while let Ok((stream, _)) = self.listener.accept().await {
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
                let now = now_ms();
                self.counted()
                    .answer(self.role, head.header(AUTH_HEADER), &body, now)
            } else {
                refused(404, "not_found")
            };
            let body = answer.as_bytes();
            let _ = write_answer(&mut stream, status, "application/json", body).await;
        }
    }
}

/// Answers what a home asks the runtime over its stream.
#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
fn tells(counted: Arc<Mutex<Counted>>, asked: Asked) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let Asked { open, mut exchange } = asked;
        assert_eq!((open.op.as_str(), open.header), ("pool", None));
        let Some(body) = exchange.whole(MAX_REQUEST_BYTES).await else {
            return;
        };
        let (status, answer) = {
            let mut counted = counted.lock().unwrap_or_else(PoisonError::into_inner);
            counted.tell(&body)
        };
        exchange.answers(status, Some(answer.len()));
        let _ = exchange.sends(answer.into_bytes()).await;
    })
}

fn refused(status: u16, error: &str) -> (u16, String) {
    let none = json::Members::new();
    (status, envelope::write_error(error, &none))
}

/// What the header of a request to `role` says its body hashes to, once it
/// is signed with the role's `key` at about `now`.
fn verified(role: Role, key: &Key, header: &str, now: u64) -> Result<Digest, Unverified> {
    let envelope = role.envelope().ok_or(Unverified::Malformed)?;
    let read = envelope.parse(header)?;
    envelope.verify(key, &read, read.integer(0)?, now)?;
    Ok(read.body())
}

/// The change a request's body asks after. Its version is read first.
fn asked_after(body: &[u8]) -> Result<u64, &'static str> {
    let Ok(Value::Object(members)) = json::read_carried(body) else {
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

    /// What a request to `role` is answered at `now`, and its status.
    fn answer(&mut self, role: Role, header: Option<&str>, body: &[u8], now: u64) -> (u16, String) {
        let verified = role.key(&held()).map_or(Err(Unverified::BadMac), |key| {
            verified(role, &key, header.unwrap_or_default(), now)
        });
        let over = match verified {
            Ok(over) => over,
            Err(why) => return refused(401, why.name()),
        };
        if body.len() > MAX_REQUEST_BYTES {
            return refused(413, "malformed");
        }
        if over != Digest::of(body) {
            return refused(401, Unverified::BadMac.name());
        }
        self.tell(body)
    }

    /// What `body` is answered, once whoever sent it is known.
    fn tell(&mut self, body: &[u8]) -> (u16, String) {
        let after = match asked_after(body) {
            Ok(after) => after,
            Err("version") => return refused(400, "unknown_version"),
            Err(why) => return refused(400, why),
        };
        self.asked.push(after);
        if self.silent {
            return refused(503, "unavailable");
        }
        let answer = self.report(after);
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

    /// The page of its counters that goes on after the change `after`.
    fn report(&self, after: u64) -> String {
        let mut changed: Vec<_> = self.held.iter().filter(|held| held.0 > after).collect();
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
    use prima::testkit::{cases, integer, text, unhex, vectors};

    use super::*;
    use crate::locus::pool::read;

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
            let read = verified(Role::Builds, &key(), text(&case["header"]), now);
            let read = read.map(|over| over.hex()).map_err(Unverified::name);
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
        for case in cases(&wire()["listener"]) {
            let (why, body) = (&case["why"], text(&case["body"]).as_bytes());
            let signed = |role: Role, key: &Key, ts: u64, body: &[u8]| {
                let ts = [prima::mac::Field::Integer(ts)];
                Some(role.envelope()?.sign(key, &ts, body).unwrap())
            };
            let own = role.key(&held()).unwrap();
            let header = match text(&case["header"]) {
                "signed" => signed(role, &own, NOW, body),
                "none" => None,
                "text" => Some(text(&case["header_text"]).to_owned()),
                "late" => signed(role, &own, NOW - prima::mac::WINDOW_MS - 1, body),
                "other_service" => {
                    let other = Role::Builds;
                    signed(other, &other.key(&held()).unwrap(), NOW, body)
                }
                "given_key" => signed(role, &held(), NOW, body),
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
            let (status, answer) = counted.answer(role, header.as_deref(), body, NOW);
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
