// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an account's directory answers whoever reads its log or writes to it
//! (`directory_wire.json`), and what the registry at the same address says of
//! the name an account holds, and of whose a name is (`registry_wire.json`,
//! `answers`).
//!
//! The directory is believed about the order of a log, every entry of which
//! is its reader's to verify (`State::walk`), and about an account being
//! closed, which nobody signs. A name is shown, and decides nothing.

use std::fmt;

use super::grammar::Address;
use super::registry::Refused;
use super::{Entry, Identifier};
use crate::digest::Digest;
use crate::jcs;
use crate::json::{self, Value};

/// The most bytes one page of a log spans, and an answer of one name.
pub const MAX_PAGE_BYTES: usize = 256 * 1024;
pub const MAX_NAME_BYTES: usize = 4 * 1024;

/// What one account's log comes to at most, by the directory's own `limits`:
/// the pages it is read by, and its entries.
const MAX_PAGES: usize = 64;
const MAX_ENTRIES: u64 = 2_000;

/// The longest a name is.
const MAX_LETTERS: usize = 39;
const PROTOCOL: &str = "cyfr-handle/v1";

/// Where a directory has the page of `account`'s log that begins with the
/// entry `from`, below its address.
pub fn page_path(account: &str, from: u64) -> String {
    // The page after the entry before it, and the first after none.
    let after = match from {
        0 => "-1".to_owned(),
        from => (from - 1).to_string(),
    };
    format!("/directory/v1/{account}?after={after}")
}

/// Where a directory takes the first entry of an account that is new, below its
/// address.
pub const REGISTER_PATH: &str = "/directory/v1/register";

/// Where a directory takes one more entry of `account`'s log, below its
/// address.
pub fn append_path(account: &str) -> String {
    format!("/directory/v1/{account}/append")
}

/// An account's log on its way from the directory, page after page. Whoever
/// reads one asks for the page that begins with the entry `from`, and has
/// `take` read what came.
#[derive(Debug)]
pub struct Pages<'a> {
    account: &'a str,
    from: u64,
    taken: usize,
    entries: Vec<Value>,
}

/// How far a log is read.
#[derive(Debug)]
pub enum Came<'a> {
    /// There is another page.
    Part(Pages<'a>),
    /// Every entry, from the one that was asked for first.
    Whole(Vec<Value>),
}

impl<'a> Pages<'a> {
    /// `account`'s log from its entry `from`.
    pub const fn new(account: &'a str, from: u64) -> Self {
        Self {
            account,
            from,
            taken: 0,
            entries: Vec::new(),
        }
    }

    /// The entry that the next page begins with.
    pub const fn from(&self) -> u64 {
        self.from
    }

    /// What `bytes`, the next page, make of it. None where they are no page of
    /// this log from there, or the log goes on for longer than one does. A page
    /// that is not the last has entries and names its own last one. The last one
    /// has the log's head, by its length and by the hash of its last entry: a log
    /// that was cut says otherwise.
    pub fn take(mut self, bytes: &[u8]) -> Option<Came<'a>> {
        let page = json::read(bytes).ok()?;
        let is_asked = page.get("identifier")?.as_text()? == self.account
            && page.get("from")?.as_integer()? == self.from;
        let entries = page.get("entries")?.as_list()?;
        let end = self.from + u64::try_from(entries.len()).ok()?;
        if !is_asked || end > MAX_ENTRIES {
            return None;
        }
        self.entries.extend_from_slice(entries);
        self.taken += 1;
        let last = page.get("next")?;
        if *last == Value::Null {
            let is_whole = page.get("length")?.as_integer()? == end
                && self.entries.last().is_none_or(|last| {
                    let hash = jcs::canonical(last).map(|it| Digest::of(it.as_bytes()).to_string());
                    hash.is_ok_and(|hash| page.get("head").and_then(Value::as_text) == Some(&hash))
                });
            return is_whole.then_some(Came::Whole(self.entries));
        }
        let goes_on = end > self.from && last.as_integer()? == end - 1 && self.taken < MAX_PAGES;
        self.from = end;
        goes_on.then_some(Came::Part(self))
    }
}

/// Whether `said`, an answer that a page is gone, is the directory's own that
/// the account is closed. What is before it may say as much of any page.
pub fn is_closed(said: &[u8]) -> bool {
    Unwritten::read(410, said) == Some(Unwritten::Gone)
}

/// The same of an answer that a page is not found: that it has no such account.
pub fn is_unknown(said: &[u8]) -> bool {
    Unwritten::read(404, said) == Some(Unwritten::NotFound)
}

/// Where a registry has the name that `account` holds, at its host.
pub fn name_path(account: &str) -> String {
    format!("/v1/identities/{account}/handle")
}

/// A name as a registry gives one: 1 to 39 of `a-z` and `0-9`, with single
/// hyphens between them.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct Name(String);

impl Name {
    pub fn parse(text: &str) -> Option<Self> {
        let part = |part: &str| {
            let plain = |byte: u8| byte.is_ascii_lowercase() || byte.is_ascii_digit();
            !part.is_empty() && part.bytes().all(plain)
        };
        let shaped = text.len() <= MAX_LETTERS && text.split('-').all(part);
        shaped.then(|| Self(text.to_owned()))
    }

    /// The name `answer` says `account` holds, where it is the answer of
    /// `registry`, the one that was asked, for that account and no other.
    pub fn read(answer: &[u8], account: &str, registry: &str) -> Option<Self> {
        let held = held(answer, registry)?;
        (held.holder.to_string() == account).then_some(held.name)
    }

    pub fn into_text(self) -> String {
        self.0
    }
}

impl fmt::Display for Name {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// Which name is whose, and where that account's log is.
struct Held {
    name: Name,
    holder: Identifier,
    directory: Address,
}

/// What `answer` of `registry`'s says is whose.
fn held(answer: &[u8], registry: &str) -> Option<Held> {
    let value = json::read(answer).ok()?;
    let fields = value.as_object()?;
    let said = |field| fields.get(field).and_then(Value::as_text);
    let its_own = said("protocol") == Some(PROTOCOL) && said("registry") == Some(registry);
    (fields.len() == 5 && its_own).then_some(())?;
    Some(Held {
        name: Name::parse(said("handle")?)?,
        holder: Identifier::parse(said("identifier")?)?,
        directory: Address::parse(said("directory")?)?,
    })
}

/// Where a registry says whose `name` is, at its host.
pub fn holder_path(name: &Name) -> String {
    format!("/v1/handles/{name}")
}

/// Whose `name` is by `answer`, where it is the answer of the registry beside
/// `directory`, the one that was asked, for that name and no other, and the
/// account is of that directory.
pub fn holder(answer: &[u8], name: &Name, directory: &Address) -> Option<Identifier> {
    let held = held(answer, directory.home().host())?;
    (held.name == *name && held.directory == *directory).then_some(held.holder)
}

/// Whether `said`, an answer that a name is not found, is the registry's own
/// that the account holds none, or nobody the name. A page that is not found by
/// anything else on the way is no word of the registry's.
pub fn is_nameless(said: &[u8]) -> bool {
    Refused::read(said) == Some(Refused::NotFound)
}

/// Whether `answer`, one that an entry was taken, is the directory's own that
/// `entry` is in `account`'s log where it says it is, now or since it was sent
/// before. An answer of another entry says nothing of this one.
pub fn is_written(answer: &[u8], account: &Identifier, entry: &Entry) -> bool {
    let answer = json::read(answer).ok();
    let said = |name| answer.as_ref()?.get(name);
    let text = |name| said(name)?.as_text();
    text("result").is_some_and(|it| ["created", "accepted", "exists"].contains(&it))
        && text("identifier") == Some(&account.to_string())
        && said("seq").and_then(Value::as_integer) == Some(entry.seq)
        && text("entry_hash") == Some(&entry.hash().to_string())
}

/// Why a directory does not take an entry, as it says itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unwritten {
    /// It has no such account.
    NotFound,
    /// The account is closed.
    Gone,
    /// The log goes on with another entry than the one this was made after.
    StaleHead,
    DuplicateKey,
    /// It is no entry.
    Invalid,
    /// It is none that may come next.
    Unverified,
    WrongDirectory,
    /// The log takes nothing more that this key signs. A recovery key's goes in
    /// where a passkey's no longer does.
    LogFull,
    /// Nothing more goes into the directory.
    Full,
    TooOften,
}

impl Unwritten {
    pub const fn name(self) -> &'static str {
        match self {
            Self::NotFound => "not_found",
            Self::Gone => "gone",
            Self::StaleHead => "stale_head",
            Self::DuplicateKey => "duplicate_key",
            Self::Invalid => "invalid",
            Self::Unverified => "unverified",
            Self::WrongDirectory => "wrong_directory",
            Self::LogFull => "log_full",
            Self::Full => "full",
            Self::TooOften => "rate_limited",
        }
    }

    /// The refusal `answer` of this HTTP `status` is. Any of 500 and above is
    /// none, whatever it says: the entry may be in the log. One is, all the same:
    /// that there is no room, which the directory says with 503 before it writes.
    pub fn read(status: u16, answer: &[u8]) -> Option<Self> {
        let answer = json::read(answer).ok()?;
        let said = |name| answer.get(name).and_then(Value::as_text);
        let error = said("error")?;
        let is_certain = match status {
            400..500 => error != "capacity",
            503 => error == "capacity",
            _ => false,
        };
        Some(match error {
            _ if !is_certain => return None,
            "not_found" => Self::NotFound,
            "gone" => Self::Gone,
            "stale_head" => Self::StaleHead,
            "duplicate_key" => Self::DuplicateKey,
            "invalid" => Self::Invalid,
            "unverified" => Self::Unverified,
            "wrong_directory" => Self::WrongDirectory,
            "log_full" => Self::LogFull,
            "rate_limited" => Self::TooOften,
            // An account has so many changes in a day.
            "capacity" if said("exhausted") == Some("writes") => Self::TooOften,
            "capacity" => Self::Full,
            _ => return None,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{integer, own_vectors, text, vectors};
    use serde_json::json;

    const ALICE: &str = "per_606daec668ee4c29dea1488f00880757b4724753e7b90fa1505e5d9a70548690";

    #[test]
    fn a_log_is_read_page_after_page() {
        assert_eq!(page_path("per_1", 0), "/directory/v1/per_1?after=-1");
        assert_eq!(page_path("per_1", 1), "/directory/v1/per_1?after=0");
        assert_eq!(page_path("per_1", 64), "/directory/v1/per_1?after=63");
        let page = |from: u64, entries: u64, next: serde_json::Value| {
            let entries: Vec<_> = (from..from + entries)
                .map(|seq| json!({"seq": seq}))
                .collect();
            let head = entries.last().map(|last| {
                let last = json::read(last.to_string().as_bytes()).unwrap();
                Digest::of(jcs::canonical(&last).unwrap().as_bytes()).to_string()
            });
            json!({
                "identifier": ALICE, "from": from, "next": next,
                "length": from + entries.len() as u64, "head": head, "entries": entries,
            })
        };
        // How many entries came, and where the log goes on.
        let take = |page: &serde_json::Value, from| {
            let pages = Pages::new(ALICE, from);
            Some(match pages.take(page.to_string().as_bytes())? {
                Came::Whole(all) => (all.len(), None),
                Came::Part(part) => (part.entries.len(), Some(part.from())),
            })
        };
        for from in [0, 7] {
            assert_eq!(take(&page(from, 2, json!(null)), from), Some((2, None)));
            assert_eq!(take(&page(from, 0, json!(null)), from), Some((0, None)));
            let goes_on = Some((2, Some(from + 2)));
            assert_eq!(take(&page(from, 2, json!(from + 1)), from), goes_on);
            // One that ends before its last entry, or after it, or at none.
            for wrong in [json!(from), json!(from + 2), json!("1"), json!(-1)] {
                assert_eq!(take(&page(from, 2, wrong), from), None);
            }
            assert_eq!(take(&page(from, 0, json!(from)), from), None);
        }
        // One from elsewhere, and one that says less.
        assert_eq!(take(&page(1, 2, json!(null)), 0), None);
        let mut others = page(0, 2, json!(null));
        others["identifier"] = "per_1".into();
        assert_eq!(take(&others, 0), None);
        for member in ["identifier", "from", "entries", "next", "head", "length"] {
            let mut less = page(0, 2, json!(null));
            less.as_object_mut().unwrap().remove(member);
            assert_eq!(take(&less, 0), None, "{member}");
        }
        assert!(Pages::new(ALICE, 0).take(b"<html>").is_none());
        // One that was cut: it has more entries, or its head is another.
        for (member, other) in [
            ("length", json!(1)),
            ("length", json!(3)),
            ("head", json!(format!("sha256:{}", "9".repeat(64)))),
        ] {
            let mut cut = page(0, 2, json!(null));
            cut[member] = other;
            assert_eq!(take(&cut, 0), None, "{member}");
        }

        // No further than a log goes, in entries and in pages.
        let limits = vectors("directory_wire");
        let limits = limits.section("limits");
        assert_eq!(integer(&limits["pages"]), MAX_PAGES as u64);
        assert_eq!(integer(&limits["entries"]), MAX_ENTRIES);
        assert_eq!(
            take(&page(MAX_ENTRIES - 1, 2, json!(null)), MAX_ENTRIES - 1),
            None
        );
        let mut pages = Pages::new(ALICE, 0);
        for from in 0..integer(&limits["pages"]) - 1 {
            assert_eq!(pages.from(), from);
            let Some(Came::Part(part)) =
                pages.take(page(from, 1, json!(from)).to_string().as_bytes())
            else {
                panic!("page {from}")
            };
            pages = part;
        }
        let one_more = page(63, 1, json!(63)).to_string();
        assert!(pages.take(one_more.as_bytes()).is_none());
    }

    #[test]
    fn what_is_not_there_is_the_directorys_and_the_registrys_own_word() {
        assert!(is_closed(br#"{"error":"gone"}"#));
        for other in [&b"<html>"[..], b"", b"{}", br#"{"error":"not_found"}"#] {
            assert!(!is_closed(other));
        }
        assert!(is_unknown(br#"{"error":"not_found"}"#));
        for other in [&b"<html>"[..], b"", b"{}", br#"{"error":"gone"}"#] {
            assert!(!is_unknown(other));
        }
        let refuses = |code: &str, more: serde_json::Value| {
            let mut first = json!({"code": code});
            for (name, value) in more.as_object().unwrap() {
                first[name] = value.clone();
            }
            is_nameless(json!({"errors": [first]}).to_string().as_bytes())
        };
        assert!(refuses("HANDLE_NOT_FOUND", json!({"message": "none"})));
        assert!(!refuses("HANDLE_NOT_FOUND", json!({})));
        assert!(!refuses("NOT_FOUND", json!({"message": "none"})));
        for other in [&b"<html>"[..], b"{}", br#"{"errors":[]}"#] {
            assert!(!is_nameless(other));
        }
    }

    #[test]
    fn a_name_is_what_a_registry_gives_one() {
        for name in ["a", "alice", "alice-2", "0-0", &"a".repeat(39)] {
            assert!(Name::parse(name).is_some(), "{name}");
        }
        let long = "a".repeat(40);
        for none in [
            "", "Alice", "-a", "a-", "a--b", "a b", "a.b", "@a", "é", &long,
        ] {
            assert!(Name::parse(none).is_none(), "{none}");
        }
    }

    /// Every answer the vectors have, read as the answer for the one name
    /// an account holds: the account's own pages read them so too.
    #[test]
    fn an_answer_is_a_name_only_as_the_asked_registrys_own_of_the_asked_account() {
        let vectors = own_vectors("registry_wire");
        let answers = vectors.section("answers").as_array().unwrap();
        assert!(answers.len() >= 16);
        let mut names = 0;
        for vector in answers {
            let said = vector["name"].as_str().unwrap();
            let bytes = vector["bytes"].as_str().unwrap().as_bytes();
            let registry = vector["registry"].as_str().unwrap();
            // Asked by the account, it is not held to a name that was asked.
            let named = serde_json::from_slice::<serde_json::Value>(bytes).ok();
            let named = named.filter(|_| {
                vector.get("error").is_none() || said == "an answer for another handle"
            });
            let named = named.map(|answer| answer["handle"].as_str().unwrap().to_owned());
            names += usize::from(named.is_some());
            let read = Name::read(bytes, ALICE, registry).map(Name::into_text);
            assert_eq!(read, named, "{said}");
            // The same bytes are no answer of another account, nor of
            // another registry.
            let other = ALICE.replace("per_6", "per_7");
            assert_eq!(Name::read(bytes, &other, registry), None, "{said}");
            assert_eq!(Name::read(bytes, ALICE, "registry.test"), None, "{said}");
        }
        assert_eq!(names, 3);
    }
    #[test]
    fn a_name_is_somebodys_by_the_asked_registrys_own_word() {
        let vectors = own_vectors("registry_wire");
        let mut theirs = 0;
        for vector in vectors.cases("answers") {
            let (bytes, registry) = (text(&vector["bytes"]), text(&vector["registry"]));
            let Some(name) = Name::parse(text(&vector["handle"])) else {
                assert!(vector.get("error").is_some());
                continue;
            };
            let ours = Address::parse(&format!("https://{registry}")).unwrap();
            let holder = holder(bytes.as_bytes(), &name, &ours);
            // One of another directory is an answer, and no account of ours.
            let result = vector.get("result");
            let result = result.filter(|it| it["directory"] == ours.as_str());
            let expected = result.map(|it| text(&it["identifier"]));
            let said = holder.map(|it| it.to_string());
            assert_eq!(said.as_deref(), expected, "{}", vector["name"]);
            theirs += usize::from(holder.is_some());
        }
        assert_eq!(theirs, 1);
        let ada = Name::parse("ada").unwrap();
        assert_eq!(holder_path(&ada), "/v1/handles/ada");
    }

    /// What a directory answers to every entry the vectors have it sent.
    #[test]
    fn an_entry_is_taken_or_refused_by_the_directorys_own_word() {
        let vectors = vectors("directory_wire");
        let (mut came, mut taken) = (std::collections::BTreeSet::new(), 0);
        for scenario in vectors.cases("scenarios") {
            let steps = scenario["steps"].as_array().unwrap();
            for step in steps.iter().filter(|it| it["request"]["method"] == "POST") {
                let (status, body) = (&step["expect"]["status"], &step["expect"]["body"]);
                let status = u16::try_from(integer(status)).unwrap();
                let answer = body.to_string();
                let named = Unwritten::read(status, answer.as_bytes()).map(Unwritten::name);
                let expected = match body["error"].as_str() {
                    Some("capacity") => Some("full"),
                    other => other,
                };
                assert_eq!(named, expected, "{answer}");
                came.extend(named);
                if status != 200 {
                    continue;
                }
                taken += 1;
                let entry = step["request"]["body"].to_string();
                let entry = Entry::read(&json::read(entry.as_bytes()).unwrap()).unwrap();
                let account = Identifier::parse(text(&body["identifier"])).unwrap();
                let is_ours = |answer: &serde_json::Value| {
                    is_written(answer.to_string().as_bytes(), &account, &entry)
                };
                assert!(is_ours(body), "{answer}");
                // Of another account, place or entry, or of none.
                for (name, other) in [
                    ("identifier", json!(format!("per_{}", "0".repeat(64)))),
                    ("seq", json!(entry.seq + 1)),
                    ("entry_hash", json!(format!("sha256:{}", "0".repeat(64)))),
                    ("result", json!("gone")),
                ] {
                    let mut changed = body.clone();
                    changed[name] = other;
                    assert!(!is_ours(&changed), "{name}");
                    changed.as_object_mut().unwrap().remove(name);
                    assert!(!is_ours(&changed), "{name}");
                }
                assert!(!is_written(b"<html>", &account, &entry));
            }
        }
        assert!(taken > 10, "{taken}");
        // No entry there is sent to an account that is not.
        let none = Unwritten::read(404, br#"{"error":"not_found"}"#);
        assert_eq!(none, Some(Unwritten::NotFound));
        assert_eq!(came.len(), 9, "{came:?}");
        let writes = br#"{"error":"capacity","exhausted":"writes"}"#;
        assert_eq!(Unwritten::read(503, writes), Some(Unwritten::TooOften));
    }

    /// It may have been taken all the same.
    #[test]
    fn what_cannot_be_certain_is_no_refusal() {
        for (status, answer) in [
            (404, &b"<html>"[..]),
            (422, b"{}"),
            (422, br#"{"result":"gone"}"#),
            (503, br#"{"error":"unavailable"}"#),
            (500, br#"{"error":"corrupt"}"#),
            (502, br#"{"error":"not_found"}"#),
            (500, br#"{"error":"gone"}"#),
            (503, br#"{"error":"invalid"}"#),
            (500, br#"{"error":"capacity","exhausted":"identities"}"#),
            (404, br#"{"error":"capacity","exhausted":"identities"}"#),
            (200, br#"{"error":"gone"}"#),
            (302, br#"{"error":"gone"}"#),
        ] {
            assert_eq!(Unwritten::read(status, answer), None, "{status}");
        }
    }
}
