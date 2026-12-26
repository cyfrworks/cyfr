// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a request to a server leaves the home, and what lets it.
//!
//! Each is decided by itself. In one transaction whoever it is for is found
//! to have the right still, the server and its tool to be as they were, and
//! the credential its person confirmed to have leave to go there once. An
//! account's token that is about to end is renewed then, its host is looked
//! up, every address it is at is judged by the one rule, and the request is
//! pinned to one that may be reached. All of that takes its time, so a
//! second transaction, of the writer, decides it over again, and what that
//! one gives leave to is what goes. Only after it has committed does the
//! teller send it. Until then nothing has left, and whatever goes wrong is
//! said to be so.

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use arca::{AthanorGrant, Lane, Tx, WriteTx};
use prima::dest::Method;
use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::teller::{Placement, RequestHead, SendLimits};
use prima::{Class, PersonId, Reason, Refusal};
use sanctum::cards::Allowed;
use sanctum::{Attach, Attached as Answered};
use tokio::time::{Instant, timeout, timeout_at};

use super::allowed::Using;
use super::asks::entered;
use super::rows::{self, Server};
use super::{TOOL_CHANGED, placed};
use crate::core::Url;
use crate::mcp::Transport;
use crate::mcp::http::{Http, Post, Posts};
use crate::ops::toolserver::{At, Attached};
use crate::places::{Place, Use};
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
const NOT_IN_TIME: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("tool_server_not_asked_in_time"),
    "The server could not be asked in time.",
);
/// The teller has the request, and has not said what came of it.
const UNHEARD: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("send_uncertain"),
    "The request may or may not have been sent.",
);

/// On whose behalf a server is asked something.
#[derive(Clone)]
pub(super) enum Whose {
    /// A call, which uses a tool.
    Call(Arc<Using>),
    /// Whoever connected it, who need not be there.
    Asking(PersonId),
}

impl Whose {
    /// Whose server it is.
    fn person(&self) -> PersonId {
        match self {
            Self::Call(of) => of.op.person(),
            Self::Asking(person) => *person,
        }
    }

    /// Enters whose it is in a transaction before a request leaves, if
    /// everything it stands on is still so in it.
    pub(super) fn stands<'x>(
        &self,
        opus: &Opus,
        tx: &impl Tx<'x>,
        server: &Server,
    ) -> Result<AthanorGrant<'x>, Refusal> {
        match self {
            Self::Asking(person) => entered(opus, tx, *person, server.ask, server.revision),
            Self::Call(of) => {
                let owner = of.op.enter(tx)?;
                let rows = tx.read_athanor(&owner);
                let server = rows::asked(&rows, server.ask, server.revision)?;
                let server = server.ok_or(TOOL_CHANGED)?;
                let tool = rows::tool(&rows, &server, &of.op.args().tool)?;
                let as_it_was = tool.is_some_and(|tool| tool.digest == of.tool.digest);
                as_it_was.then_some(owner).ok_or(TOOL_CHANGED)
            }
        }
    }

    /// The same in the last transaction there is before the tool is used: the
    /// use goes out as this commits.
    fn goes<'x>(
        &self,
        opus: &Opus,
        tx: &WriteTx<'x>,
        server: &Server,
    ) -> Result<AthanorGrant<'x>, Refusal> {
        let owner = self.stands(opus, tx, server)?;
        if let Self::Call(of) = self {
            of.goes(opus, tx, &owner)?;
        }
        Ok(owner)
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
            At::Url(address) => Ok(Box::new(Http(Arc::new(Outward {
                opus: self.clone(),
                to: Url::parse(&address.url).ok_or(rows::CORRUPT)?,
                attached: address.attached.clone(),
                server: server.clone(),
                whose,
            })))),
            At::Program(name) => {
                let person = whose.person();
                let (uses, of) = (whose.clone(), (self.clone(), server.clone()));
                let uses = entering(move |tx| uses.goes(&of.0, tx, &of.1));
                let (opus, server) = (self.clone(), server.clone());
                let enter = entering(move |tx| whose.stands(&opus, tx, &server));
                let programs = self.programs();
                let program = programs.as_server(name.clone(), person, enter, uses);
                Ok(Box::new(program))
            }
        }
    }
}

/// What lets out the requests to one server for one of whom it serves.
struct Outward {
    opus: Opus,
    to: Url,
    attached: Option<Attached>,
    server: Server,
    whose: Whose,
}

impl Outward {
    /// Leave to attach the credential its person signed for to the one
    /// request of the digest `line`, if all it stands on is so in `tx`.
    fn leave<'x>(&self, tx: &impl Tx<'x>, line: Digest) -> Result<Allowed, Refusal> {
        let owner = self.whose.stands(&self.opus, tx, &self.server)?;
        let signed = self.server.as_signed()?.ok_or(UNATTACHED)?;
        let cards = self.opus.sanctum.cards();
        cards.tool_server(tx, &owner, &signed, Method::Post, line)
    }

    /// `post` as the teller is to send it, with the leave to and a place
    /// there. It has not left.
    async fn readies(self: Arc<Self>, post: Post) -> Result<(Place, Allowed, Attach), Refusal> {
        let left = post.until.saturating_duration_since(Instant::now());
        let place = self.opus.place(self.whose.person(), Use::Ask, left).await?;
        let attached = self.attached.as_ref().ok_or(UNATTACHED)?;
        let (name, template) = placed(attached)?;
        let head = RequestHead {
            method: Method::Post,
            url: self.to.form(),
            headers: post.headers,
        };
        let request = rows::json(&(&head, Digest::of(&post.body)))?;
        let line = Digest::of(request.as_bytes());
        let store = self.opus.sanctum.store();
        let of = self.clone();
        let allowed = store.read(move |tx| of.leave(tx, line)).await?;
        drop(self.opus.renewed(allowed).await?);
        let address = self.opus.pins(&self.to).await?;
        // The renewal and the lookup took their time. The credential is
        // handed over, as it is by now, for what a transaction of the writer
        // finds so, and commits.
        let of = self.clone();
        let allowed = store.write(Lane::Normal, move |tx| {
            if post.is_use {
                drop(of.whose.goes(&of.opus, tx, &of.server)?);
            }
            of.leave(tx, line)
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
        Ok((place, allowed, attach))
    }
}

impl Posts for Arc<Outward> {
    fn post(&self, post: Post) -> BoxFuture<'_, Result<Answered, Refusal>> {
        Box::pin(async move {
            let until = post.until;
            let ready = timeout_at(until, self.clone().readies(post)).await;
            let (place, allowed, attach) = ready.map_err(|_| NOT_IN_TIME)??;
            // From here it may be on its way.
            let sent = timeout_at(until, place.sends(allowed, attach)).await;
            sent.map_err(|_| UNHEARD)?
        })
    }
}
