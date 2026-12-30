// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each role of a home's Locus counted of the memory its work held, as
//! the role answers for it (`locus_pool.json`).
//!
//! Every role is asked the same: for what changed after a change that is
//! named, and answers a report of at most `MAX_COUNTERS` counters in the order
//! they last changed. The runtime is asked over the home's stream to it; the
//! others by a request that says which home asks, signed under a key of each
//! one's own. Each says what is that home's and what is nobody's, and leaves
//! every other home's out, so that a page is empty only where nothing follows.
//! An answer is read strictly or not at all.

use std::time::Duration;

use prima::HomeId;
use prima::json::{self, Members, Value};
use prima::locus::envelope::AUTH_HEADER;
use prima::locus::pool::HolderKind;
use prima::mac::{Envelope, Field, FieldType, Key, is_value};

use super::{LocusClient, Way, http, now_ms};
use crate::core::usage::{Counter, is_told};
use crate::ports::LocusRole;

/// The version every request and answer carries as `v`.
pub(crate) const VERSION: u64 = 2;
pub(crate) const ROUTE: &str = "/locus/v1/pool";
/// The most counters one report has.
pub(crate) const MAX_COUNTERS: usize = 256;
/// The most bytes an answer spans. A report of the most counters, each as
/// long as one is, is under it.
const MAX_ANSWER_BYTES: usize = 256 * 1024;
const MAX_ANSWER_VALUES: usize = MAX_ANSWER_BYTES / 4;
/// The status by which a role refuses the header of a request.
const UNAUTHORIZED: u16 = 401;
/// How long one answer is waited for.
const ASK_WITHIN: Duration = Duration::from_secs(5);

/// A role of a Locus that has a report.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Role {
    Runtime,
    Builds,
    Backends,
}

const FIELDS: &[(&str, FieldType)] = &[("home", FieldType::Text), ("ts", FieldType::Integer)];

/// A request for the report of the role `label` is of, which is signed.
const fn asks(label: &'static str) -> Envelope {
    Envelope {
        label,
        kind: "pool",
        fields: FIELDS,
    }
}

const BUILDS: Envelope = asks("cyfr-locus/v1/builds/pool");
const BACKENDS: Envelope = asks("cyfr-locus/v1/backends/pool");

impl Role {
    pub(crate) const ALL: [Self; 3] = [Self::Runtime, Self::Builds, Self::Backends];

    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Runtime => "runtime",
            Self::Builds => "builds",
            Self::Backends => "backends",
        }
    }

    /// The header of a request to it, where it is asked under a key. No
    /// role's verifies as another's.
    pub(crate) const fn envelope(self) -> Option<&'static Envelope> {
        match self {
            Self::Runtime => None,
            Self::Builds => Some(&BUILDS),
            Self::Backends => Some(&BACKENDS),
        }
    }

    /// The key requests to it are signed with, from the one it holds. It
    /// signs nothing else, and no other of the role's keys comes from it.
    pub(crate) fn key(self, held: &Key) -> Option<Key> {
        prima::mac::derive(held, self.envelope()?.label, &[]).ok()
    }

    fn sign(self, key: &Key, home: HomeId, ts: u64, body: &[u8]) -> Option<String> {
        let values = [Field::Text(home.as_str()), Field::Integer(ts)];
        self.envelope()?.sign(key, &values, body).ok()
    }
}

/// A page of a role's report, of which a home keeps this.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Report {
    /// The start of what counts there: its numbers begin again with it.
    pub(crate) boot: String,
    /// In the order they last changed.
    pub(crate) counters: Vec<Counter>,
    /// Whether more changed after these.
    pub(crate) more: bool,
}

/// The body that asks for what changed after the change `after`.
fn request_body(after: u64) -> String {
    // The version goes first, as every wire of a Locus writes it.
    format!("{{\"v\":{VERSION},\"after\":{after}}}")
}

/// The report an answer at `status` has. Any other answer has none.
pub(crate) fn read(status: u16, body: &[u8]) -> Option<Report> {
    let answer = json::read_carried(body, MAX_ANSWER_VALUES)
        .ok()
        .filter(|_| status == 200)?;
    let members = answer.as_object().filter(|members| members.len() == 2)?;
    (members.get("v")?.as_integer()? == VERSION).then_some(())?;
    Report::read(members.get("report")?)
}

fn whole(members: &Members, name: &str) -> Option<u64> {
    members.get(name)?.as_integer()
}

/// The text of `name`, which is `Some(None)` where there is no such member.
fn optional(
    members: &Members,
    name: &str,
    is: impl FnOnce(&str) -> bool,
) -> Option<Option<String>> {
    match members.get(name) {
        None => Some(None),
        Some(value) => Some(Some(value.as_text().filter(|text| is(text))?.to_owned())),
    }
}

impl Report {
    /// Exactly its members, each in its bounds.
    fn read(value: &Value) -> Option<Self> {
        let members = value.as_object()?;
        let next = members.get("next");
        (members.len() == 7 + usize::from(next.is_some())).then_some(())?;
        let next = match next {
            None => None,
            Some(next) => Some(next.as_integer().filter(|next| *next > 0)?),
        };
        // What the machine holds as a whole is no person's use.
        for name in ["budget", "work", "floor", "used"] {
            whole(members, name)?;
        }
        let wall = members.get("wall")?.as_text()?;
        ["given", "no_room", "lacking"]
            .contains(&wall)
            .then_some(())?;
        let boot = members.get("boot")?.as_text()?;
        let hex = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
        (boot.len() == 32 && boot.bytes().all(hex)).then_some(())?;
        let counters = members.get("counters")?.as_list()?;
        (counters.len() <= MAX_COUNTERS).then_some(())?;
        let counters: Vec<Counter> = counters.iter().map(counter).collect::<Option<_>>()?;
        counters
            .is_sorted_by(|one, next| one.rev < next.rev)
            .then_some(Self {
                boot: boot.to_owned(),
                counters,
                more: next.is_some(),
            })
    }
}

/// One counter: exactly its members, each in its bounds.
fn counter(value: &Value) -> Option<Counter> {
    /// What it counted besides, which a home does not keep.
    const BESIDES: [&str; 7] = [
        "bytes",
        "measured_ms",
        "cpu_ms",
        "peak_bytes",
        "cap",
        "machine",
        "either",
    ];
    let members = value.as_object()?;
    for name in BESIDES {
        whole(members, name)?;
    }
    let athanor = optional(members, "athanor", is_value)?;
    let subject = optional(members, "subject", is_subject)?;
    let given = [&athanor, &subject].into_iter().flatten().count();
    (members.len() == BESIDES.len() + 4 + given).then_some(())?;
    let name = members.get("kind")?.as_text()?;
    let kind = HolderKind::ALL.into_iter().find(|it| it.name() == name)?;
    // An athanor has one computer, which is no row's.
    (kind != HolderKind::Computer || subject.is_none()).then_some(())?;
    Some(Counter {
        rev: whole(members, "rev").filter(|rev| *rev > 0)?,
        day: day(members.get("day")?.as_text()?)?,
        athanor,
        kind,
        subject,
        mib_ms: whole(members, "mib_ms")?,
    })
}

/// 1 to 64 letters, digits and `._:-`.
fn is_subject(text: &str) -> bool {
    let of = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b':' | b'-');
    (1..=64).contains(&text.len()) && text.bytes().all(of)
}

/// The day `text` is, as `YYYY-MM-DD`, since 1970-01-01.
fn day(text: &str) -> Option<i64> {
    let mut parts = text.splitn(3, '-');
    let mut digits = |long: usize| {
        let part = parts.next()?;
        let spelled = part.len() == long && part.bytes().all(|b| b.is_ascii_digit());
        spelled.then(|| part.parse::<i64>().ok()).flatten()
    };
    let (year, month, day) = (digits(4)?, digits(2)?, digits(2)?);
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let february = 28 + i64::from(leap);
    let long = [31, february, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    let before = usize::try_from(month - 1).ok()?;
    (1..=*long.get(before)?).contains(&day).then_some(())?;
    let months: i64 = long.iter().take(before).sum();
    // How many days the years from 0 to `year` have, which is not among
    // them: 0 is a leap year, as the calendar is carried back.
    let years = |year: i64| year * 365 + (year + 3) / 4 - (year + 99) / 100 + (year + 399) / 400;
    Some(years(year) - years(1970) + months + day - 1)
}

/// Where a role listens.
pub(crate) struct Listens<'l> {
    way: &'l Way,
    role: LocusRole,
    at: &'l str,
}

/// How a role is asked for its report.
pub(crate) enum By<'l> {
    /// Over the home's stream to its Locus.
    Stream(&'l LocusClient),
    /// Where it listens, on this way to it, as this home, under the key its
    /// requests are signed with.
    Http(Listens<'l>, HomeId, Key),
}

impl By<'_> {
    /// What `role` counted after the change `after`. None when it says
    /// nothing that reads, or tells this home of anything that is another's:
    /// then none of it is believed.
    pub(crate) async fn ask(&self, role: Role, after: u64) -> Option<Report> {
        let body = request_body(after);
        let (most, within) = (MAX_ANSWER_BYTES, ASK_WITHIN);
        let (home, (status, answer)) = match self {
            Self::Stream(locus) => {
                let runtime = locus.runtime().await.ok()?;
                let asked = runtime.ask("pool", body.into_bytes(), most, within);
                (locus.home, asked.await.ok()?)
            }
            Self::Http(there, home, key) => {
                let header = role.sign(key, *home, now_ms(), body.as_bytes())?;
                let headers = [
                    (AUTH_HEADER, header.as_str()),
                    ("content-type", "application/json"),
                ];
                let body = body.as_bytes();
                let (connects, to) = (there.way.reaches(there.role, there.at), (there.at, ROUTE));
                let posted = http::post(connects, to, &headers, body, most, within);
                let (status, answer) = posted.await.ok()?;
                if status == UNAUTHORIZED {
                    there.way.doubt.arises();
                }
                (*home, (status, answer))
            }
        };
        let report = read(status, &answer)?;
        let told = report.counters.iter().all(|it| is_told(it, home));
        told.then_some(report)
    }
}

impl LocusClient {
    /// Every role of the home's Locus that is there, and how it is asked.
    pub(crate) fn reporters(&self) -> Vec<(Role, By<'_>)> {
        let given = |role| self.given(role).map(|by| (role, by));
        Role::ALL.into_iter().filter_map(given).collect()
    }

    /// How `role` is asked, if this home has it.
    fn given(&self, role: Role) -> Option<By<'_>> {
        let http = |way, role, at, key| Some(By::Http(Listens { way, role, at }, self.home, key));
        match role {
            Role::Runtime => self.has_runs.then_some(By::Stream(self)),
            Role::Builds => {
                let builds = self.builds.as_ref()?;
                let key = role.key(&builds.key)?;
                http(&builds.way, LocusRole::Builds, builds.address.as_str(), key)
            }
            Role::Backends => {
                let backends = self.backends.as_ref()?;
                let key = backends.key.pool().ok()?;
                http(
                    &backends.way,
                    LocusRole::Backends,
                    backends.address.as_str(),
                    key,
                )
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use prima::Secret;
    use prima::digest::Digest;
    use prima::testkit::{cases, integer, text, unhex, vectors};

    use super::*;

    type Json = serde_json::Value;

    fn wire() -> &'static Json {
        vectors("locus_pool").section("wire")
    }

    /// The home the file's headers name.
    fn home() -> HomeId {
        HomeId::parse("abcdefghijklmnop").unwrap()
    }

    fn key(hex: &Json) -> Key {
        Secret::new(unhex(hex).try_into().unwrap())
    }

    fn same(one: &Key, other: &Key) -> bool {
        // Two keys are one if they sign alike.
        let signed = |key: &Key| Role::Builds.sign(key, home(), 1, b"").unwrap();
        signed(one) == signed(other)
    }

    /// Every section of the file is somebody's to read: what holds Locus's
    /// memory is its own and says nothing on a wire, `counter_kinds` is
    /// Prima's, and of `wire` each member is read by a test here or by one of
    /// the Locus a test plays (`testkit::locus::pool`).
    #[test]
    fn locus_pool_sections() {
        vectors("locus_pool").assert_sections(
            &["counter_kinds", "counters", "wire"],
            &[
                "allowance_bytes",
                "allowance_ms",
                "cap_bytes",
                "floor_bytes",
                "floor_runners",
                "kinds",
                "least_cap_bytes",
                "machine_bytes",
                "machine_ceiling_bytes",
                "processors",
                "relay_bytes",
                "room_wait_ms",
                "stale_ms",
            ],
        );
        let members: Vec<&str> = wire().as_object().unwrap().keys().map(|it| &**it).collect();
        let mut read = vec![
            "answer",
            "auth_header",
            "body",
            "key_hex",
            "reports",
            "route",
            "services",
            "ts",
            "version",
        ];
        read.extend(crate::testkit::locus::pool::READ);
        read.sort_unstable();
        let mut members = members;
        members.sort_unstable();
        assert_eq!(members, read);
    }

    #[test]
    fn locus_pool_counters() {
        let counters = vectors("locus_pool").section("counters").clone();
        let most = [
            integer(&counters["max_counters"]),
            integer(&counters["report_counters"]),
        ];
        let held = [crate::core::usage::MAX_COUNTERS, MAX_COUNTERS as u64];
        assert_eq!(most, held);
    }

    #[test]
    fn locus_pool_wire_requests() {
        let wire = wire();
        assert_eq!(integer(&wire["version"]), VERSION);
        assert_eq!(text(&wire["route"]), ROUTE);
        assert_eq!(text(&wire["auth_header"]), AUTH_HEADER);
        let body = text(&wire["body"]);
        assert_eq!(request_body(512), body);
        let services = wire["services"].as_object().unwrap();
        let signed = Role::ALL.map(|role| role.envelope().map(|its| (role, its)));
        let signed: Vec<_> = signed.into_iter().flatten().collect();
        assert_eq!(services.len(), signed.len());
        for (role, envelope) in signed {
            let service = &services[role.name()];
            assert_eq!(text(&service["label"]), envelope.label);
            // What the builds service holds is derived from what it was given.
            let held = service.get("request_key_hex").unwrap_or(&wire["key_hex"]);
            let signs = role.key(&key(held)).unwrap();
            assert!(same(&signs, &key(&service["pool_key_hex"])));
            let header = role.sign(&signs, home(), integer(&wire["ts"]), body.as_bytes());
            assert_eq!(header.as_deref(), Some(text(&service["header"])));
        }
    }

    /// Every role that is there is asked where it listens, each under the key
    /// that is made of what it holds, and as the home.
    #[test]
    fn a_home_asks_every_role_it_has() {
        use crate::LocusEndpoint;
        use crate::testkit::locus::runtime::Runtime;
        use crate::testkit::locus::worker::{SERVICE, root};
        let asks = |builds: Option<&str>, backends: Option<&str>| {
            let endpoint = LocusEndpoint {
                dial: std::sync::Arc::new(Runtime::nowhere()),
                service: SERVICE.to_owned(),
                root: root(),
                builds: builds.map(str::to_owned),
                backends: backends.map(str::to_owned),
            };
            let locus = LocusClient::new(home(), Some(endpoint));
            let asked = locus.reporters().into_iter().map(|(role, by)| match by {
                By::Stream(_) => (role, None),
                By::Http(there, of, key) => {
                    let held = match role {
                        Role::Builds => root().builds_key(),
                        _ => root().backends_key(),
                    };
                    assert!(of == home() && there.role.name() == role.name());
                    assert!(same(&key, &role.key(&held).unwrap()));
                    (role, Some(there.at.to_owned()))
                }
            });
            asked.collect::<Vec<_>>()
        };
        let at = |role, address: &str| (role, Some(address.to_owned()));
        let (runtime, builds) = ((Role::Runtime, None), at(Role::Builds, "locus:1"));
        let backends = at(Role::Backends, "locus:2");
        let all = [runtime.clone(), builds.clone(), backends.clone()];
        assert_eq!(asks(Some("locus:1"), Some("locus:2")), all);
        assert_eq!(asks(Some("locus:1"), None), [runtime.clone(), builds]);
        assert_eq!(asks(None, Some("locus:2")), [runtime, backends]);
        assert!(LocusClient::new(home(), None).reporters().is_empty());
    }

    #[test]
    fn locus_pool_wire_reports() {
        let (mut taken, mut refused) = (0, 0);
        for case in cases(&wire()["reports"]) {
            let why = &case["why"];
            let report = &case["report"];
            // A refused one is written here as its answer would be.
            let written = format!(r#"{{"v":2,"report":{report}}}"#);
            let read_of = read(200, written.as_bytes());
            let Some(answer) = case["answer"].as_str() else {
                refused += 1;
                assert_eq!(read_of, None, "{why}");
                continue;
            };
            taken += 1;
            let counter = |it: &Json| Counter {
                rev: integer(&it["rev"]),
                day: day(text(&it["day"])).unwrap(),
                athanor: it.get("athanor").map(|it| text(it).to_owned()),
                kind: HolderKind::ALL
                    .into_iter()
                    .find(|kind| it["kind"] == kind.name())
                    .unwrap(),
                subject: it.get("subject").map(|it| text(it).to_owned()),
                mib_ms: integer(&it["mib_ms"]),
            };
            let counters = report["counters"].as_array().unwrap();
            let expected = Report {
                boot: text(&report["boot"]).to_owned(),
                counters: counters.iter().map(counter).collect(),
                more: report.get("next").is_some(),
            };
            assert_eq!(read(200, answer.as_bytes()), Some(expected), "{why}");
            assert_eq!(read_of, read(200, answer.as_bytes()), "{why}");
            assert!(answer.len() < MAX_ANSWER_BYTES);
        }
        assert_eq!((taken, refused), (19, 42));
        let answer = text(&wire()["answer"]);
        assert_eq!(read(200, answer.as_bytes()).unwrap().counters.len(), 1);
    }

    #[test]
    fn what_is_no_answer_of_this_wire_has_no_report() {
        let answer = text(&wire()["answer"]);
        for status in [201, 400, 401, 413, 503] {
            assert_eq!(read(status, answer.as_bytes()), None, "{status}");
        }
        for other in [
            answer.replacen(r#""v":2"#, r#""v":1"#, 1),
            answer.replacen(r#""v":2"#, r#""v":"2""#, 1),
            answer.replacen(r#""v":2,"#, "", 1),
            answer.replacen(r#""v":2"#, r#""v":2,"ok":true"#, 1),
            format!("{answer}x"),
            r#"{"v":2}"#.to_owned(),
            String::new(),
        ] {
            assert_eq!(read(200, other.as_bytes()), None, "{other}");
        }
    }

    #[test]
    fn a_day_is_counted_from_the_first_of_1970() {
        for (text, number) in [
            ("1970-01-01", 0),
            ("1970-03-01", 59),
            ("1972-02-29", 789),
            ("1972-03-01", 790),
            ("1969-12-31", -1),
            ("2000-02-29", 11_016),
            ("2026-11-27", 20_784),
            ("0000-01-01", -719_528),
            ("0001-01-01", -719_162),
            ("9999-12-31", 2_932_896),
        ] {
            assert_eq!(day(text), Some(number), "{text}");
        }
        for text in [
            "1900-02-29",
            "2026-02-29",
            "2026-00-10",
            "2026-13-01",
            "2026-04-31",
            "2026-04-00",
            "2026-4-011",
            "2026/04/01",
            "+026-04-01",
            "2026-04-1é",
            "",
        ] {
            assert_eq!(day(text), None, "{text}");
        }
    }

    /// The body a header is over is part of what it signs.
    #[test]
    fn a_header_is_over_its_body() {
        let key = Secret::new([7; 32]);
        let header = Role::Builds.sign(&key, home(), 5, b"one").unwrap();
        let read = BUILDS.parse(&header).unwrap();
        assert_eq!(read.body(), Digest::of(b"one"));
    }
}
