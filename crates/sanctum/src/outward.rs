// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What leaves the home without a credential. Whatever carries one goes by
//! the teller (`Custody::send`).

use std::net::SocketAddr;

use prima::task::BoxFuture;
use prima::teller::{RequestHead, SendLimits, TellerRefusal};
use prima::{Class, Reason, Refusal};

use crate::custody::{self, Attached};

/// Nothing is sent to where a request's host is.
pub const ELSEWHERE: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("outward_address_refused"),
    "The server is at an address CYFR does not send to.",
);
/// The server answers more than whoever asked reads.
pub const TOO_LONG: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("outward_answer_too_long"),
    "The server answered more than CYFR reads.",
);
/// Its answer began and did not end.
pub const CUT: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("outward_answer_cut"),
    "The server's answer broke off.",
);

/// What kept an answer from whoever asked for one, by whichever way the
/// request was to leave the home.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unheard {
    /// The home sends nothing to where the host is.
    Elsewhere,
    /// It is longer than is read.
    TooLong,
    /// Nobody was there, or their answer did not come or did not end.
    NoAnswer,
    /// The home's own teller cannot be used, and nobody was asked.
    Ourselves,
}

impl Unheard {
    /// What `why` is of these, or none for what the home itself decided.
    pub fn of(why: &Refusal) -> Option<Self> {
        let by_teller = |rule| custody::refusal(rule, false).reason;
        let is = |reasons: [Reason; 2]| reasons.contains(&why.reason);
        if is([ELSEWHERE.reason, by_teller(TellerRefusal::AddressRefused)]) {
            Some(Self::Elsewhere)
        } else if is([TOO_LONG.reason, by_teller(TellerRefusal::TooLarge)]) {
            Some(Self::TooLong)
        } else if why.reason == custody::UNAVAILABLE.reason {
            Some(Self::Ourselves)
        } else {
            let class = why.class;
            matches!(
                class,
                Class::Unavailable | Class::Timeout | Class::Uncertain
            )
            .then_some(Self::NoAnswer)
        }
    }
}

/// One request that carries no credential, as the domain that makes it decided
/// that it goes.
#[derive(Clone, PartialEq, Eq)]
pub struct Unattached {
    /// Its URL is an http or https one, whose host is the name the other end
    /// is to be known by.
    pub head: RequestHead,
    /// The one address it goes to, of those its host is at.
    pub address: SocketAddr,
    pub limits: SendLimits,
    pub body: Vec<u8>,
}

/// What is sent, and never what it says.
impl std::fmt::Debug for Unattached {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?} and a body of {} bytes", self.head, self.body.len())
    }
}

/// What sends a request out of the home that carries no credential. No domain
/// speaks TLS to anybody, and `cyfrd` implements it.
pub trait OutwardHttp: Send + Sync {
    /// Sends `request` once, to its address if the home's one rule lets its
    /// host be there and nowhere else, and answers what came back as it came:
    /// a redirect is an answer like any other. A refusal of class `uncertain`
    /// says that it may have left, and any other that it did not.
    fn send(&self, request: Unattached) -> BoxFuture<'_, Result<Attached, Refusal>>;
}
