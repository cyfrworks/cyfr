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
use prima::{Class, PersonId, Reason, Refusal};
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
use crate::places::Use;
use crate::programs::entering;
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
/// On whose behalf a server is asked something.
#[derive(Clone)]
pub(super) enum Whose {
    /// A call of a tool that was declared so.
    Call(Arc<Admitted<ToolserverCall>>, Digest),
    /// Whoever connected it, who need not be there.
    Asking(PersonId),
}

impl Whose {
    /// Whose server it is.
    fn person(&self) -> PersonId {
        match self {
            Self::Call(op, _) => op.person(),
            Self::Asking(person) => *person,
        }
    }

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

impl Opus {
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
            At::Program(name) => {
                let person = whose.person();
                let (opus, server) = (self.clone(), server.clone());
                let enter = entering(move |tx| whose.stands(&opus, tx, &server));
                let programs = self.programs();
                Ok(Box::new(programs.as_server(name.clone(), person, enter)))
            }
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
            let left = post.until.saturating_duration_since(Instant::now());
            let place = self.opus.place(self.whose.person(), Use::Ask, left).await?;
            let address = self.opus.pins(to).await?;
            let attached = self.attached.as_ref().ok_or(UNATTACHED)?;
            let (name, template) = placed(attached)?;
            let head = RequestHead {
                method: Method::Post,
                url: to.form(),
                headers: post.headers,
            };
            let request = rows::json(&(&head, Digest::of(&post.body)))?;
            let line = Digest::of(request.as_bytes());
            let (opus, server) = (self.opus.clone(), self.server.clone());
            let (whose, cards) = (self.whose.clone(), self.opus.sanctum.cards());
            // The lookup took its time. The credential is handed over for
            // what a transaction of the writer finds so now, and commits.
            let allowed = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
                let owner = whose.stands(&opus, tx, &server)?;
                let signed = server.as_signed()?.ok_or(UNATTACHED)?;
                cards.tool_server(tx, &owner, &signed, Method::Post, line)
            });
            let allowed = allowed.await?;
            let left = post.until.saturating_duration_since(Instant::now());
            let attach = Attach {
                line,
                head,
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
            place.sends(allowed, attach).await
        })
    }
}
