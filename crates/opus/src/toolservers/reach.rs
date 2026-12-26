// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a request to a server leaves the home, and what lets it.
//!
//! Each is decided by itself. Its host is looked up, every address it is at
//! is judged by the one rule, and the request is pinned to one that may be
//! reached. Then, in one transaction, whoever it is for is found to have the
//! right still, the server and its tool to be as they were, and the
//! credential its person confirmed is given leave to go there once. Only
//! after that has committed does the teller send it.

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use arca::{AthanorGrant, Lane, WriteTx};
use prima::dest::Method;
use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::teller::{Placement, RequestHead, SendLimits};
use prima::{Class, EntryId, PersonId, Reason, Refusal};
use sanctum::cards::{Allowed, To};
use sanctum::{Admitted, Attach, Attached as Answered};
use tokio::time::{Instant, timeout};

use super::asks::entered;
use super::rows::{self, Server};
use super::{TOOL_CHANGED, placed};
use crate::core::Url;
use crate::mcp::Transport;
use crate::mcp::http::{Http, Post, Posts};
use crate::ops::ToolserverCall;
use crate::ops::toolserver::{At, Attached};
use crate::{EgressPolicy, Opus};

/// How long the lookup of a host may take.
const FOUND_WITHIN: Duration = Duration::from_secs(10);

const NO_EGRESS: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_egress_unknown"),
    "Nothing says yet where this home may send to.",
);
const NOT_FOUND: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_not_found"),
    "There is nothing at the server's address.",
);
pub(super) const NOT_REACHED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("tool_server_address_refused"),
    "The server is at an address CYFR does not send to.",
);
/// Nothing sends a request for this home that carries no credential: the
/// teller sends one with a credential of the vault, and Opus speaks to
/// nobody over TLS itself.
const UNATTACHED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_without_credential"),
    "CYFR reaches a server only with a credential of your vault for now.",
);
const NO_LEAVE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_credential_unavailable"),
    "Your vault does not give its credentials to servers yet.",
);
const NO_SESSION: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_program_unavailable"),
    "CYFR does not speak to a program of yours as a server yet.",
);

/// On whose behalf a server is asked something.
#[derive(Clone)]
pub(super) enum Whose {
    /// A call of a tool that was declared so.
    Call(Arc<Admitted<ToolserverCall>>, Digest),
    /// Whoever connected it, who need not be there.
    Asking(PersonId),
}

impl Whose {
    /// Enters whose it is in the transaction before a request leaves, if
    /// everything it stands on is still so in it.
    fn stands<'x>(
        &self,
        opus: &Opus,
        tx: &WriteTx<'x>,
        server: &Server,
    ) -> Result<AthanorGrant<'x>, Refusal> {
        match self {
            Self::Asking(person) => entered(opus, tx, *person, server.ask, server.revision),
            Self::Call(op, digest) => {
                let owner = op.enter(tx)?;
                let rows = tx.athanor(&owner);
                let same = rows::asked(&rows, server.ask, server.revision)?;
                let tool = rows::tool(&rows, &server.name, &op.args().tool)?;
                let as_it_was = tool.is_some_and(|tool| tool.digest == *digest);
                (same.is_some() && as_it_was)
                    .then_some(owner)
                    .ok_or(TOOL_CHANGED)
            }
        }
    }
}

/// Who gives leave to attach a server's credential.
#[derive(Default)]
pub(crate) enum Leave {
    /// Nobody does in this release.
    #[default]
    None,
    /// A test does, as Sanctum would.
    #[cfg(feature = "testkit")]
    Given(crate::testkit::Leaves),
}

impl Opus {
    /// Leave to attach the credential `entry` to one request to `to`: the
    /// one its person confirmed when they connected the server. It is asked
    /// for in the transaction that finds the server so, by whoever entered
    /// `owner`'s rows there.
    fn leave_to_attach<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        entry: EntryId,
        to: &To,
    ) -> Result<Allowed, Refusal> {
        match &self.links.leave {
            Leave::None => {
                let _ = (tx, owner, entry, to);
                Err(NO_LEAVE)
            }
            #[cfg(feature = "testkit")]
            Leave::Given(leaves) => leaves.leave(self.sanctum.store(), owner, entry, to),
        }
    }

    /// What the operator says of where a request may go.
    pub(super) fn egress(&self) -> Result<&EgressPolicy, Refusal> {
        let endpoint = self.locus.endpoint().map_err(|_| NO_EGRESS)?;
        Ok(&endpoint.egress)
    }

    /// The address a request to `to` is pinned to: one its host is at that
    /// may be reached.
    async fn pins(&self, to: &Url) -> Result<SocketAddr, Refusal> {
        let egress = self.egress()?;
        let at = match to.literal() {
            Some(address) => vec![address],
            None => {
                let found = timeout(FOUND_WITHIN, self.names.lookup(to.name())).await;
                found.unwrap_or_default()
            }
        };
        if at.is_empty() {
            return Err(NOT_FOUND);
        }
        let address = egress.pick(to.name(), at).ok_or(NOT_REACHED)?;
        Ok(SocketAddr::new(address, to.port))
    }

    /// What carries messages to `server`, for whoever `whose` is.
    pub(super) fn reaches(
        &self,
        server: &Server,
        whose: Whose,
    ) -> Result<Box<dyn Transport>, Refusal> {
        match &server.at {
            At::Url(address) => Ok(Box::new(Http {
                at: Url::parse(&address.url).ok_or(rows::CORRUPT)?,
                posts: Outward {
                    opus: self.clone(),
                    server: server.clone(),
                    attached: address.attached.clone(),
                    whose,
                },
            })),
            At::Program(_) => Err(NO_SESSION),
        }
    }
}

/// What lets out the requests to one server for one of whom it serves.
struct Outward {
    opus: Opus,
    server: Server,
    attached: Option<Attached>,
    whose: Whose,
}

impl Posts for Outward {
    fn is_attached(&self) -> bool {
        self.attached.is_some()
    }

    fn post<'a>(&'a self, to: &'a Url, post: Post) -> BoxFuture<'a, Result<Answered, Refusal>> {
        Box::pin(async move {
            let address = self.opus.pins(to).await?;
            let attached = self.attached.as_ref().ok_or(UNATTACHED)?;
            let (name, template) = placed(attached)?;
            let (opus, server) = (self.opus.clone(), self.server.clone());
            let (whose, entry) = (self.whose.clone(), attached.entry);
            let goes = To {
                method: Method::Post,
                host: to.name().to_owned(),
                path: to.path().to_owned(),
            };
            // The lookup took its time. The credential is handed over for
            // what a transaction of the writer finds so now, and commits.
            let allowed = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
                let owner = whose.stands(&opus, tx, &server)?;
                opus.leave_to_attach(tx, &owner, entry, &goes)
            });
            let allowed = allowed.await?;
            let left = post.until.saturating_duration_since(Instant::now());
            let attach = Attach {
                line: allowed.line(),
                head: RequestHead {
                    method: Method::Post,
                    url: to.form(),
                    headers: post.headers,
                },
                address,
                placement: Placement::Header { name, template },
                field: None,
                limits: SendLimits {
                    request_bytes: post.body.len() as u64,
                    response_bytes: post.most as u64,
                    timeout_ms: u64::try_from(left.as_millis()).unwrap_or(u64::MAX),
                },
                body: post.body,
            };
            self.opus.sanctum.custody().send(allowed, attach).await
        })
    }
}
