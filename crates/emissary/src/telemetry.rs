// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much a home is asked and how long it takes to answer, for whoever
//! runs it: counts and times by the way a request was admitted. Nothing here
//! names anyone, an address or a path, or says what was asked or answered.

use std::collections::BTreeMap;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use hyper::StatusCode;
use serde::Serialize;

use crate::Home;

/// What was asked one way.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize)]
struct Counted {
    answered: u64,
    /// Of those, the ones that were told why not.
    refused: u64,
    /// How long all of them took, from their head to their answer's.
    micros: u64,
}

#[derive(Default)]
pub(crate) struct Counts(Mutex<BTreeMap<&'static str, Counted>>);

#[derive(Serialize)]
struct Said {
    /// The connections, sockets and chats that are open.
    open: usize,
    /// The sessions, chats and devices that hold a socket.
    holders: usize,
    /// The calls and subscriptions of nobody that were refused.
    refused_of_nobody: u64,
    requests: BTreeMap<&'static str, Counted>,
}

impl Counts {
    /// Counts one request that was admitted as `admitted` says, answered
    /// `status` after `took`.
    pub(crate) fn count(&self, admitted: &'static str, status: StatusCode, took: Duration) {
        let mut counts = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let counted = counts.entry(admitted).or_default();
        counted.answered += 1;
        if status.is_client_error() || status.is_server_error() {
            counted.refused += 1;
        }
        let took = u64::try_from(took.as_micros()).unwrap_or(u64::MAX);
        counted.micros = counted.micros.saturating_add(took);
    }

    /// All of it as `home` stands now, as JSON.
    pub(crate) fn said(&self, home: &Home) -> String {
        let requests = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let said = Said {
            open: *home.open.borrow(),
            holders: home.holders.with_a_socket(),
            refused_of_nobody: home.sanctum.refused_of_nobody(),
            requests: requests.clone(),
        };
        serde_json::to_string(&said).unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_way_in_is_counted_by_itself_and_a_refusal_as_one() {
        let counts = Counts::default();
        let took = Duration::from_micros(250);
        counts.count("call", StatusCode::OK, took);
        counts.count("call", StatusCode::FORBIDDEN, took);
        counts.count("call", StatusCode::SERVICE_UNAVAILABLE, took);
        counts.count("sync", StatusCode::SWITCHING_PROTOCOLS, took);
        counts.count("ShellAssets", StatusCode::NOT_MODIFIED, Duration::MAX);
        let counts = counts.0.lock().unwrap();
        let of = |answered, refused, micros| Counted {
            answered,
            refused,
            micros,
        };
        assert_eq!(counts["call"], of(3, 2, 750));
        assert_eq!(counts["sync"], of(1, 0, 250));
        assert_eq!(counts["ShellAssets"], of(1, 0, u64::MAX));
    }
}
