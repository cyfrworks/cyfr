// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an account's directory answers whoever reads its log
//! (`directory_wire.json`), and what the registry at the same address says of
//! the name the account holds (`registry_wire.json`, `answers`).
//!
//! The directory is believed about the order of a log, every entry of which
//! is its reader's to verify (`State::walk`), and about an account being
//! closed, which nobody signs. A name is shown, and decides nothing.

use std::fmt;

use super::grammar::Address;
use crate::json::{self, Value};

/// The most bytes one page of a log spans, and an answer of one name.
pub const MAX_PAGE_BYTES: usize = 256 * 1024;
pub const MAX_NAME_BYTES: usize = 4 * 1024;

/// The most pages a log is read by, and the most entries it has.
pub const MAX_PAGES: usize = 64;
pub const MAX_ENTRIES: usize = 4_096;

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

/// Where a directory takes one more entry of `account`'s log, below its
/// address.
pub fn append_path(account: &str) -> String {
    format!("/directory/v1/{account}/append")
}

/// One page of an account's log.
#[derive(Debug, Clone, PartialEq)]
pub struct Page {
    pub entries: Vec<Value>,
    /// Where the next page begins. None for the last.
    pub next: Option<u64>,
}

impl Page {
    /// The page `bytes` are, of `account`'s log from its entry `from`. One
    /// that is not the last names its own last entry.
    pub fn read(bytes: &[u8], account: &str, from: u64) -> Option<Self> {
        let value = json::read(bytes).ok()?;
        let named = value.get("identifier")?.as_text()? == account;
        let begins = value.get("from")?.as_integer()? == from;
        let entries = value.get("entries")?.as_list()?.to_vec();
        let last = value.get("next")?;
        let next = if *last == Value::Null {
            None
        } else {
            Some(last.as_integer().filter(|last| *last >= from)? + 1)
        };
        (named && begins).then_some(Self { entries, next })
    }
}

/// Whether `said`, an answer that a page is gone, is the directory's own that
/// the account is closed. What is before it may say as much of any page.
pub fn is_closed(said: &[u8]) -> bool {
    let said = json::read(said).ok();
    let error = said.as_ref().and_then(|said| said.get("error"));
    error.and_then(Value::as_text) == Some("gone")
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
        let value = json::read(answer).ok()?;
        let fields = value.as_object()?;
        let said = |field| fields.get(field).and_then(Value::as_text);
        let directory = said("directory").and_then(Address::parse);
        let its_own = said("protocol") == Some(PROTOCOL) && said("registry") == Some(registry);
        let of_it = said("identifier") == Some(account) && directory.is_some();
        let whole = fields.len() == 5 && its_own && of_it;
        said("handle").filter(|_| whole).and_then(Self::parse)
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

/// Whether `said`, an answer that a name is not found, is the registry's own
/// that the account holds none: an object whose `errors` begin with one of
/// that code and a message (`directory_wire.json`, `handles`). A page that is
/// not found by anything else on the way is no word of the registry's.
pub fn is_nameless(said: &[u8]) -> bool {
    let said = json::read(said).ok();
    let errors = said.as_ref().and_then(|said| said.get("errors"));
    let first = errors.and_then(Value::as_list).and_then(<[_]>::first);
    let text = |field| first?.get(field)?.as_text();
    text("code") == Some("HANDLE_NOT_FOUND") && text("message").is_some()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::own_vectors;
    use serde_json::json;

    const ALICE: &str = "per_606daec668ee4c29dea1488f00880757b4724753e7b90fa1505e5d9a70548690";

    #[test]
    fn a_log_is_read_page_after_page() {
        assert_eq!(page_path("per_1", 0), "/directory/v1/per_1?after=-1");
        assert_eq!(page_path("per_1", 1), "/directory/v1/per_1?after=0");
        assert_eq!(page_path("per_1", 64), "/directory/v1/per_1?after=63");
        let page = |from: u64, next: serde_json::Value| {
            let entries = json!([{"seq": from}, {"seq": from + 1}]);
            json!({"identifier": ALICE, "from": from, "entries": entries, "next": next})
        };
        let read = |page: &serde_json::Value, from| {
            let page = Page::read(page.to_string().as_bytes(), ALICE, from)?;
            Some((page.entries.len(), page.next))
        };
        assert_eq!(read(&page(0, json!(null)), 0), Some((2, None)));
        assert_eq!(read(&page(2, json!(3)), 2), Some((2, Some(4))));
        // One from elsewhere, one that goes back, and one that says less.
        assert_eq!(read(&page(1, json!(null)), 0), None);
        assert_eq!(read(&page(2, json!(1)), 2), None);
        let mut others = page(0, json!(null));
        others["identifier"] = "per_1".into();
        assert_eq!(read(&others, 0), None);
        for member in ["identifier", "from", "entries", "next"] {
            let mut less = page(0, json!(null));
            less.as_object_mut().unwrap().remove(member);
            assert_eq!(read(&less, 0), None, "{member}");
        }
        assert_eq!(Page::read(b"<html>", ALICE, 0), None);
    }

    #[test]
    fn what_is_not_there_is_the_directorys_and_the_registrys_own_word() {
        assert!(is_closed(br#"{"error":"gone"}"#));
        for other in [&b"<html>"[..], b"", b"{}", br#"{"error":"not_found"}"#] {
            assert!(!is_closed(other));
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
}
