// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which listener a connection came in by, and what a route decides before
//! the Gate.

use std::net::SocketAddr;

/// The listener that accepted a connection. No byte of a request changes
/// it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Ingress {
    /// This machine alone.
    Loopback,
    /// The edge network's reverse proxy.
    Proxy,
    /// The socket shared with the tunnel.
    Tunnel,
    /// The socket a hosting daemon hands a home.
    HomeSocket,
}

/// Who is at the other end of a connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Peer {
    Address(SocketAddr),
    /// A process on this machine, by the user the kernel says it runs as.
    Process {
        uid: u32,
    },
}

/// A connection and the listener it came in by.
pub struct AcceptedIngress<C> {
    ingress: Ingress,
    peer: Peer,
    connection: C,
}

impl<C> AcceptedIngress<C> {
    /// Says which listener accepted `connection`. `cyfrd`'s listeners alone
    /// call this: the structure check refuses it anywhere else.
    pub fn seal(ingress: Ingress, peer: Peer, connection: C) -> Self {
        Self {
            ingress,
            peer,
            connection,
        }
    }

    pub fn ingress(&self) -> Ingress {
        self.ingress
    }

    pub fn peer(&self) -> &Peer {
        &self.peer
    }

    pub fn into_connection(self) -> C {
        self.connection
    }
}

/// How a request may be answered before the Gate. Every route names one of
/// these or is a door, whose messages each name an operation. The set is
/// `contracts/admission.json`'s, entry for entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AdmissionEntry {
    /// The screen's own files, the same bytes for everyone.
    ShellAssets,
    /// An account key's signature over this home's challenge.
    SignIn,
    /// One open frame's files, by its id in the path.
    FrameAssets,
    /// A chat platform's message, verified as that platform's.
    ChatSignature,
    /// A verified chat message from a sender paired with nobody.
    ChannelPairing,
    /// A runner's host call, under its attempt's keys.
    HostApi,
}

impl AdmissionEntry {
    pub const ALL: [Self; 6] = [
        Self::ShellAssets,
        Self::SignIn,
        Self::FrameAssets,
        Self::ChatSignature,
        Self::ChannelPairing,
        Self::HostApi,
    ];

    pub const fn name(self) -> &'static str {
        match self {
            Self::ShellAssets => "ShellAssets",
            Self::SignIn => "SignIn",
            Self::FrameAssets => "FrameAssets",
            Self::ChatSignature => "ChatSignature",
            Self::ChannelPairing => "ChannelPairing",
            Self::HostApi => "HostApi",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::contracts_json;

    #[test]
    fn the_entries_are_the_contracts_own() {
        let table = contracts_json("admission.json");
        let mut declared: Vec<_> = table["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|entry| entry["name"].as_str().unwrap())
            .collect();
        let mut named: Vec<_> = AdmissionEntry::ALL.map(AdmissionEntry::name).to_vec();
        declared.sort_unstable();
        named.sort_unstable();
        assert_eq!(declared, named);
    }
}
