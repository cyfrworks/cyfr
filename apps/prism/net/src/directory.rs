// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Reading an account's log, and what the account is called, at the account
//! service. The log is verified by the host, entry by entry; here it is only
//! put together from its pages.

use std::time::Duration;

use hyper::{Method, StatusCode};
use prism_host::prima::identity::Identifier;
use prism_host::prima::identity::directory::{
    MAX_ENTRIES, MAX_NAME_BYTES, MAX_PAGE_BYTES, MAX_PAGES, Name, Page, is_closed, is_nameless,
    name_path, page_path,
};
use prism_host::prima::identity::grammar::Address;
use prism_host::prima::json::Value;
use prism_host::signin::Directory;

use crate::http::{Answer, As, Bounds, Way};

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
        answer.ok_or(Unread::Unreachable)
    }

    /// Every entry of `account`'s log. An account the directory has none of
    /// has no entry.
    async fn log(&self, account: &str) -> Result<Vec<Value>, Unread> {
        let home = self.directory.home();
        let below = &self.directory.as_str()[home.as_str().len()..];
        let (mut all, mut from) = (Vec::new(), 0);
        for _ in 0..MAX_PAGES {
            let path = format!("{below}{}", page_path(account, from));
            let answer = self.asks(&path, MAX_PAGE_BYTES).await?;
            let page = match answer.status {
                StatusCode::OK => Page::read(&answer.body, account, from),
                StatusCode::GONE if is_closed(&answer.body) => return Err(Unread::Closed),
                StatusCode::NOT_FOUND if from == 0 => return Ok(all),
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

    /// What `account` is called: the name it holds, or its own ID where it
    /// holds none.
    async fn handle(&self, account: &str) -> Result<String, Unread> {
        let answer = self.asks(&name_path(account), MAX_NAME_BYTES).await?;
        let name = match answer.status {
            StatusCode::OK => {
                let name = Name::read(&answer.body, account, &self.way.place.host);
                name.map(Name::into_text)
            }
            StatusCode::NOT_FOUND if is_nameless(&answer.body) => Some(account.to_owned()),
            _ => None,
        };
        name.ok_or(Unread::Unreachable)
    }

    pub(crate) async fn reads(&self, account: &Identifier) -> Directory {
        let account = account.to_string();
        let reads = async {
            let log = self.log(&account).await?;
            // An account there is none of is called nothing.
            let handle = if log.is_empty() {
                String::new()
            } else {
                self.handle(&account).await?
            };
            Ok(Directory::Answered { log, handle })
        };
        match reads.await {
            Ok(answered) => answered,
            Err(Unread::Closed) => Directory::Closed,
            Err(Unread::Unreachable) => Directory::Unreachable,
        }
    }
}
