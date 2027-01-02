// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An account's log at the account service: reading it, sending the entries that
//! the host has for it, and what the account is called. The log is verified by
//! the host, entry by entry; here it is only put together from its pages.

use std::time::Duration;

use hyper::{Method, StatusCode};
use prism_host::prima::identity::directory::{
    MAX_ENTRIES, MAX_NAME_BYTES, MAX_PAGE_BYTES, MAX_PAGES, Name, Page, REGISTER_PATH, Unwritten,
    append_path, is_closed, is_nameless, is_written, name_path, page_path,
};
use prism_host::prima::identity::grammar::Address;
use prism_host::prima::identity::registry::Undone;
use prism_host::prima::identity::{Entry, Identifier};
use prism_host::prima::jcs;
use prism_host::prima::json::Value;
use prism_host::signin::{Called, Directory};

use crate::http::{Answer, As, Bounds, Way};
use crate::registry::wait;
use crate::{JSON, WORD};

/// How long one page, or a name, may take.
const WITHIN: Duration = Duration::from_secs(10);

/// The account service: a directory, and the registry at the same host.
pub(crate) struct Service {
    pub(crate) way: Way,
    pub(crate) directory: Address,
}

/// Why there is no log.
enum Unread {
    Closed,
    /// Nothing that can be read came.
    Unreachable,
}

impl Service {
    /// What is at `path` of its host, where that spans at most so many `bytes`.
    pub(crate) async fn asks(&self, path: &str, bytes: usize) -> Option<Answer> {
        let request = self.way.request(Method::GET, path, As::Nobody)?;
        let within = WITHIN;
        self.way.asks(request, Bounds { bytes, within }).await.ok()
    }

    /// Every entry of `account`'s log. One the directory has none of cannot be
    /// read: it is asked for accounts alone that there are.
    async fn log(&self, account: &str) -> Result<Vec<Value>, Unread> {
        let below = self.below();
        let (mut all, mut from) = (Vec::new(), 0);
        for _ in 0..MAX_PAGES {
            let path = format!("{below}{}", page_path(account, from));
            let answer = self.asks(&path, MAX_PAGE_BYTES).await;
            let answer = answer.ok_or(Unread::Unreachable)?;
            let page = match answer.status {
                StatusCode::OK => Page::read(&answer.body, account, from),
                StatusCode::GONE if is_closed(&answer.body) => return Err(Unread::Closed),
                _ => None,
            };
            let page = page.ok_or(Unread::Unreachable)?;
            all.extend(page.entries);
            if all.len() > MAX_ENTRIES {
                return Err(Unread::Unreachable);
            }
            match page.next {
                None => return Ok(all),
                Some(next) => from = next,
            }
        }
        Err(Unread::Unreachable)
    }

    /// Has the directory take `first`, which `account` begins with. One that it
    /// has already it takes alike, so after an answer that was lost the same is
    /// sent again.
    ///
    /// Whoever makes an account by it owes its person this, or there is one that
    /// nobody can open: they say that they saved their recovery code before the
    /// first entry is sent; both entries are kept, to be sent again as they are;
    /// and it is made once the log, read at the end, is these two.
    #[cfg_attr(not(test), expect(dead_code, reason = "the host makes no account yet"))]
    pub(crate) async fn registers(
        &self,
        account: &Identifier,
        first: &Entry,
    ) -> Result<(), Undone<Unwritten>> {
        self.writes(REGISTER_PATH, account, first).await
    }

    /// Has the directory take `entry` as the next of `account`'s log, as it does
    /// the first.
    #[cfg_attr(not(test), expect(dead_code, reason = "the host makes no account yet"))]
    pub(crate) async fn appends(
        &self,
        account: &Identifier,
        entry: &Entry,
    ) -> Result<(), Undone<Unwritten>> {
        let path = append_path(&account.to_string());
        self.writes(&path, account, entry).await
    }

    async fn writes(
        &self,
        path: &str,
        account: &Identifier,
        entry: &Entry,
    ) -> Result<(), Undone<Unwritten>> {
        let sent = jcs::canonical(&entry.to_json()).map_err(|_| Undone::Nothing)?;
        let to = format!("{}{path}", self.below());
        let to = (to.as_str(), As::Nobody);
        let answer = self.way.posts(to, (JSON, sent), Vec::new(), WORD).await;
        let answer = answer.ok_or(Undone::Nothing)?;
        if answer.status == StatusCode::OK && is_written(&answer.body, account, entry) {
            return Ok(());
        }
        Err(
            match Unwritten::read(answer.status.as_u16(), &answer.body) {
                Some(Unwritten::TooOften) => Undone::TooOften(wait(&answer.headers)),
                Some(why) => Undone::Refused(why),
                None => Undone::Nothing,
            },
        )
    }

    /// What of the directory's address is below its host.
    fn below(&self) -> &str {
        &self.directory.as_str()[self.directory.home().as_str().len()..]
    }

    /// What `account` is called.
    async fn handle(&self, account: &str) -> Called {
        let Some(answer) = self.asks(&name_path(account), MAX_NAME_BYTES).await else {
            return Called::Unread;
        };
        match answer.status {
            StatusCode::OK => {
                let name = Name::read(&answer.body, account, &self.way.place.host);
                name.map_or(Called::Unread, |it| Called::Held(it.into_text()))
            }
            StatusCode::NOT_FOUND if is_nameless(&answer.body) => Called::Nothing,
            _ => Called::Unread,
        }
    }

    pub(crate) async fn reads(&self, account: &Identifier) -> Directory {
        let account = account.to_string();
        let reads = async {
            let log = self.log(&account).await?;
            let handle = self.handle(&account).await;
            Ok(Directory::Answered { log, handle })
        };
        match reads.await {
            Ok(answered) => answered,
            Err(Unread::Closed) => Directory::Closed,
            Err(Unread::Unreachable) => Directory::Unreachable,
        }
    }
}
