// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who a request is from, by the one thing it presents.
//!
//! A person is there by a session, and a chat calls by a token of its own.
//! What presents neither is nobody, and the Gate tells it so.

use hyper::HeaderMap;
use prima::{Class, Ingress, Refusal, SessionId, Stage, StandingId};
use sanctum::{Caller, Client, Sanctum};

use crate::serve::Arrived;
use crate::site::{Presented, Reached};

/// What a request presented, and from where, to be looked up as often as
/// anyone has to know who it is from.
pub(crate) struct Asking {
    ingress: Ingress,
    /// Where whoever sent it is, for their tries to be counted by.
    client: Client,
    presented: Presented,
}

impl Asking {
    pub(crate) fn of(
        arrived: Arrived,
        reached: &Reached,
        headers: &HeaderMap,
    ) -> Result<Self, Refusal> {
        Ok(Self {
            ingress: arrived.ingress,
            client: arrived.client,
            presented: Presented::of(reached, headers)?,
        })
    }

    /// The page a session's cookie came from, if that is what was
    /// presented.
    pub(crate) fn page(&self) -> Option<&str> {
        self.presented.page()
    }

    /// Whoever it is, as the home has them now. A session that is over, a
    /// token that is none and one whose chat does not act for anyone now are
    /// all nobody's. Trouble of the home's own is said as it is, and so is
    /// that too many tokens that are none were tried from there.
    pub(crate) async fn caller(&self, sanctum: &Sanctum) -> Result<Caller, Refusal> {
        let nobody = Caller::Anonymous(self.ingress);
        let found = match &self.presented {
            Presented::Nothing => return Ok(nobody),
            Presented::Token(token) => {
                let channels = sanctum.channels().at(self.client);
                channels.token(token, self.ingress).await
            }
            Presented::Session(token, origin) => {
                let people = sanctum.people();
                let found = people.session(token, origin, self.ingress).await;
                found.map(Caller::from)
            }
        };
        match found {
            // The second is of a chat whose person the home knows, and has not
            // read the account of for too long: it waits, as a paused one does.
            Err(why) if why.class == Class::Unauthenticated || why.stage == Stage::Whose => {
                Ok(nobody)
            }
            found => found,
        }
    }
}

/// Whose sockets are counted together, and whose calls. A person is not
/// counted as one: whoever has got one of their sessions keeps them from
/// nothing they do by another.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Holder {
    Session(SessionId),
    Chat(StandingId),
    /// By what the home calls it.
    Device(String),
}

impl Holder {
    /// None for nobody, who holds none.
    pub(crate) fn of(caller: &Caller) -> Option<Self> {
        let session = caller.session().map(|it| Self::Session(it.id()));
        session.or(caller.standing().map(Self::Chat))
    }
}
