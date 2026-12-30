// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Reading the account directory over HTTP (`directory_wire.json`), at the
//! one address the home was told. It is believed about the order of a log,
//! every entry of which Sanctum verifies itself, and about an account being
//! closed, which nobody signs: that ends access and never gives any. The
//! registry at the same address, which its host names, is believed about the
//! name an account holds, which nobody signs either: a name is shown, and
//! decides nothing.

use std::time::Duration;

use emissary::io::Whole;
use hyper::header::{ACCEPT, HeaderValue};
use hyper::{Request, StatusCode, Uri};
use prima::identity::grammar::Address;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal, json};
use rustls::pki_types::ServerName;
use sanctum::{ACCOUNT_UNKNOWN, DirectoryTransport, Logged, Naming};
use tokio::time::timeout;
use tokio_rustls::TlsConnector;

use crate::opening::Stop;
use crate::outward::{Answer, ask, dial, trusts};

/// How long one page may take, and the most it spans.
const WITHIN: Duration = Duration::from_secs(10);
const MAX_PAGE_BYTES: usize = 256 * 1024;
/// The most a registry's answer of one name spans.
const MAX_NAME_BYTES: usize = 4 * 1024;

const UNREAD: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("directory_unreachable"),
    "The account directory cannot be reached just now.",
);

pub(crate) struct PinnedDirectory {
    address: Address,
    host: String,
    port: u16,
    /// None for an address without TLS.
    tls: Option<(TlsConnector, ServerName<'static>)>,
}

impl PinnedDirectory {
    pub(crate) fn new(address: Address, roots: &[String]) -> Result<Self, Stop> {
        let wrong = || Stop::Refused("the description: directory is not an address".to_owned());
        let url: Uri = address.as_str().parse().map_err(|_| wrong())?;
        let host = url.host().ok_or_else(wrong)?.to_owned();
        let secure = url.scheme_str() == Some("https");
        // Read whether or not they are needed: a root that is none is a
        // mistake somebody has to hear of.
        let tls = trusts("directory_roots", roots)?;
        let tls = secure.then(|| {
            let name = ServerName::try_from(host.clone()).map_err(|_| wrong())?;
            Ok::<_, Stop>((tls, name))
        });
        Ok(Self {
            host,
            port: url.port_u16().unwrap_or(if secure { 443 } else { 80 }),
            tls: tls.transpose()?,
            address,
        })
    }

    /// What the directory answers whoever gets `path` of it, for an
    /// `account` it could name.
    async fn asks(&self, account: &str, path: &str) -> Result<Answer, Refusal> {
        let named = |b: u8| b.is_ascii_alphanumeric() || b == b'_';
        if account.is_empty() || !account.bytes().all(named) {
            return Err(ACCOUNT_UNKNOWN);
        }
        let url = format!("{}{path}", self.address.as_str());
        let url: Uri = url.parse().map_err(|_| ACCOUNT_UNKNOWN)?;
        let name = self.tls.as_ref().map(|(tls, name)| (tls, name.clone()));
        let stream = dial((self.host.as_str(), self.port), name).await;
        let stream = stream.map_err(|_| UNREAD)?;
        let mut request = Request::new(Whole::default());
        let json = HeaderValue::from_static("application/json");
        request.headers_mut().insert(ACCEPT, json);
        ask(stream, &url, request).await.map_err(|_| UNREAD)
    }

    /// One page of `account`'s log, from its entry `from`.
    async fn page(&self, account: &str, from: u64) -> Result<Logged, Refusal> {
        // The page after the entry before it, and the first after none.
        let after = match from {
            0 => "-1".to_owned(),
            from => (from - 1).to_string(),
        };
        let path = format!("/directory/v1/{account}?after={after}");
        let answer = self.asks(account, &path).await?;
        match answer.status {
            StatusCode::OK => {
                let page = answer.whole(MAX_PAGE_BYTES).await;
                page.map(Logged::Page).map_err(|_| UNREAD)
            }
            // What is before it may say that a page is gone. That an account
            // is, the directory says in words of its own.
            StatusCode::GONE => {
                let closed = says_gone(answer).await.then_some(Logged::Closed);
                closed.ok_or(ACCOUNT_UNKNOWN)
            }
            // It has none by that name.
            StatusCode::NOT_FOUND => Err(ACCOUNT_UNKNOWN),
            // Whatever else it says, and wherever it points, is no log.
            _ => Err(UNREAD),
        }
    }

    /// What the registry beside the directory says of the name `account`
    /// holds (`directory_wire.json`, `handles`): its answer, or that the
    /// account holds none, which it says in a refusal of its own. A page that
    /// is not found by anything else on the way is no word of the registry's.
    async fn named(&self, account: &str) -> Result<Naming, Refusal> {
        let path = format!("/v1/identities/{account}/handle");
        let answer = self.asks(account, &path).await?;
        let status = answer.status;
        let said = answer.whole(MAX_NAME_BYTES).await.map_err(|_| UNREAD)?;
        match status {
            StatusCode::OK => Ok(Naming::Answer {
                registry: self.host.clone(),
                answer: said,
            }),
            StatusCode::NOT_FOUND if refuses(&said, "HANDLE_NOT_FOUND") => Ok(Naming::Nameless),
            // One that asks too often, or of a registry in trouble, has no
            // answer yet.
            _ => Err(UNREAD),
        }
    }
}

/// Whether `said` is a registry's refusal by `code`: an object whose `errors`
/// begin with one of that code and a message (`directory_wire.json`,
/// `handles`).
fn refuses(said: &[u8], code: &str) -> bool {
    let said = json::read(said).ok();
    let errors = said.as_ref().and_then(|said| said.get("errors"));
    let first = errors.and_then(json::Value::as_list).and_then(<[_]>::first);
    let text = |field| first?.get(field)?.as_text();
    text("code") == Some(code) && text("message").is_some()
}

/// Whether `answer` is a directory's own that an account is closed.
async fn says_gone(answer: Answer) -> bool {
    let said = answer.whole(MAX_PAGE_BYTES).await.unwrap_or_default();
    let said = json::read(&said).ok();
    let error = said.as_ref().and_then(|said| said.get("error"));
    error.and_then(json::Value::as_text) == Some("gone")
}

impl DirectoryTransport for PinnedDirectory {
    fn log(&self, account: &str, from: u64) -> BoxFuture<'_, Result<Logged, Refusal>> {
        let account = account.to_owned();
        Box::pin(async move {
            let page = timeout(WITHIN, self.page(&account, from)).await;
            page.unwrap_or(Err(UNREAD))
        })
    }

    fn name(&self, account: &str) -> BoxFuture<'_, Result<Naming, Refusal>> {
        let account = account.to_owned();
        Box::pin(async move {
            let named = timeout(WITHIN, self.named(&account)).await;
            named.unwrap_or(Err(UNREAD))
        })
    }
}
#[cfg(test)]
#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
#[path = "../tests/unit/directory.rs"]
mod tests;
