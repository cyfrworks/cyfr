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
        let next = match value.get("next")? {
            Value::Null => None,
            last => Some(last.as_integer().filter(|last| *last >= from)? + 1),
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
#[derive(Debug, Clone, PartialEq, Eq)]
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
