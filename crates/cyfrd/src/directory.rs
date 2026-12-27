// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Reading the account directory over HTTP (`directory_wire.json`), at the
//! one address the home was told. It is believed about nothing but the order
//! of a log: Sanctum verifies every entry itself.

use std::time::Duration;

use emissary::io::Whole;
use hyper::header::{ACCEPT, HeaderValue};
use hyper::{Request, StatusCode, Uri};
use prima::identity::grammar::Address;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal};
use rustls::pki_types::ServerName;
use sanctum::DirectoryTransport;
use tokio::time::timeout;
use tokio_rustls::TlsConnector;

use crate::opening::Stop;
use crate::outward::{ask, dial, trusts};

/// How long one page may take, and the most it spans.
const WITHIN: Duration = Duration::from_secs(10);
const MAX_PAGE_BYTES: usize = 256 * 1024;

const UNREAD: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("directory_unreachable"),
    "The account directory cannot be reached just now.",
);
const UNKNOWN: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("account_unknown"),
    "The account directory knows no such account.",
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

    /// One page of `account`'s log, from its entry `from`.
    async fn page(&self, account: &str, from: u64) -> Result<Vec<u8>, Refusal> {
        let named = |b: u8| b.is_ascii_alphanumeric() || b == b'_';
        if account.is_empty() || !account.bytes().all(named) {
            return Err(UNKNOWN);
        }
        // The page after the entry before it, and the first after none.
        let after = match from {
            0 => "-1".to_owned(),
            from => (from - 1).to_string(),
        };
        let base = self.address.as_str();
        let url = format!("{base}/directory/v1/{account}?after={after}");
        let url: Uri = url.parse().map_err(|_| UNKNOWN)?;
        let name = self.tls.as_ref().map(|(tls, name)| (tls, name.clone()));
        let stream = dial((self.host.as_str(), self.port), name).await;
        let stream = stream.map_err(|_| UNREAD)?;
        let mut request = Request::new(Whole::default());
        let json = HeaderValue::from_static("application/json");
        request.headers_mut().insert(ACCEPT, json);
        let answer = ask(stream, &url, request).await.map_err(|_| UNREAD)?;
        match answer.status {
            StatusCode::OK => answer.whole(MAX_PAGE_BYTES).await.map_err(|_| UNREAD),
            // It has none by that name, or has one no more.
            StatusCode::NOT_FOUND | StatusCode::GONE => Err(UNKNOWN),
            // Whatever else it says, and wherever it points, is no log.
            _ => Err(UNREAD),
        }
    }
}

impl DirectoryTransport for PinnedDirectory {
    fn log(&self, account: &str, from: u64) -> BoxFuture<'_, Result<Vec<u8>, Refusal>> {
        let account = account.to_owned();
        Box::pin(async move {
            let page = timeout(WITHIN, self.page(&account, from)).await;
            page.unwrap_or(Err(UNREAD))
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
