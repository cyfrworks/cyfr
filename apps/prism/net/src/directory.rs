// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An account's log at the account service: reading it, sending the entry that
//! the host has for it, and what the account is called. The log is verified by
//! the host, entry by entry; here it is only put together from its pages.

use std::time::Duration;

use hyper::{Method, StatusCode};
use prism_host::prima::identity::directory::{
    MAX_ENTRIES, MAX_NAME_BYTES, MAX_PAGE_BYTES, MAX_PAGES, Name, Page, append_path, is_closed,
    is_nameless, name_path, page_path,
};
use prism_host::prima::identity::grammar::Address;
use prism_host::prima::identity::{Entry, Identifier};
use prism_host::prima::jcs;
use prism_host::prima::json::Value;
use prism_host::signin::{Called, Directory};

use crate::http::{Answer, As, Bounds, Way};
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
    async fn asks(&self, path: &str, bytes: usize) -> Result<Answer, Unread> {
        let request = self.way.request(Method::GET, path, As::Nobody);
        let request = request.ok_or(Unread::Unreachable)?;
        let within = WITHIN;
        let answer = self.way.asks(request, Bounds { bytes, within }).await;
        answer.map_err(|_| Unread::Unreachable)
    }

    /// Every entry of `account`'s log. One the directory has none of cannot be
    /// read: it is asked for accounts alone that there are.
    async fn log(&self, account: &str) -> Result<Vec<Value>, Unread> {
        let below = self.below();
        let (mut all, mut from) = (Vec::new(), 0);
        for _ in 0..MAX_PAGES {
            let path = format!("{below}{}", page_path(account, from));
            let answer = self.asks(&path, MAX_PAGE_BYTES).await?;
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

    /// Sends `entry` to the directory. Whether it took it is the log's to say:
    /// it answers one that it has already alike, and its answer may be lost.
    pub(crate) async fn appends(&self, account: &Identifier, entry: &Entry) {
        let below = self.below();
        let path = format!("{below}{}", append_path(&account.to_string()));
        if let Ok(entry) = jcs::canonical(&entry.to_json()) {
            let to = (path.as_str(), As::Nobody);
            let _ = self.way.posts(to, (JSON, entry), Vec::new(), WORD).await;
        }
    }

    /// What of the directory's address is below its host.
    fn below(&self) -> &str {
        &self.directory.as_str()[self.directory.home().as_str().len()..]
    }

    /// What `account` is called.
    async fn handle(&self, account: &str) -> Called {
        let Ok(answer) = self.asks(&name_path(account), MAX_NAME_BYTES).await else {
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
