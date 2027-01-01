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

/// What a request that presents or is given a credential is held to, by
/// where it says it was made from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum OriginRule {
    /// A browser attaches what it holds to whatever asks: the request says
    /// it was made from the home's own page, to the letter.
    Browser,
    /// Whoever holds the credential attached it: the request need not say
    /// where it was made from, and one that does names the home's own page.
    Machine,
}

impl OriginRule {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Browser => "browser",
            Self::Machine => "machine",
        }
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
    /// The home's one-use setup token, beside such a signature.
    Setup,
    /// A one-use invitation's code, beside such a signature.
    Invite,
    /// Nothing: whoever asks is shown which home this is.
    HomeProof,
    /// A one-use ticket a device was issued over its channel.
    DeviceUnlock,
    /// A device's certificate and proof, or a first device's hello.
    DeviceChannel,
    /// A one-use state that names one pending grant.
    OAuthCallback,
    /// A shared secret's signature over a delivery's raw body.
    WebhookSignature,
    /// A chat platform's message, verified as that platform's.
    ChatSignature,
    /// A verified chat message from a sender paired with nobody.
    ChannelPairing,
    /// The link's secret, and then each peer as it stands.
    LinkAdmit,
    /// Whether the home answers, and whether it takes anything new.
    Health,
    /// Counts and timings, on the listener of this machine alone.
    Telemetry,
}

impl AdmissionEntry {
    pub const ALL: [Self; 14] = [
        Self::ShellAssets,
        Self::SignIn,
        Self::Setup,
        Self::Invite,
        Self::HomeProof,
        Self::DeviceUnlock,
        Self::DeviceChannel,
        Self::OAuthCallback,
        Self::WebhookSignature,
        Self::ChatSignature,
        Self::ChannelPairing,
        Self::LinkAdmit,
        Self::Health,
        Self::Telemetry,
    ];

    pub const fn name(self) -> &'static str {
        match self {
            Self::ShellAssets => "ShellAssets",
            Self::SignIn => "SignIn",
            Self::Setup => "Setup",
            Self::Invite => "Invite",
            Self::HomeProof => "HomeProof",
            Self::DeviceUnlock => "DeviceUnlock",
            Self::DeviceChannel => "DeviceChannel",
            Self::OAuthCallback => "OAuthCallback",
            Self::WebhookSignature => "WebhookSignature",
            Self::ChatSignature => "ChatSignature",
            Self::ChannelPairing => "ChannelPairing",
            Self::LinkAdmit => "LinkAdmit",
            Self::Health => "Health",
            Self::Telemetry => "Telemetry",
        }
    }

    /// What a request that presents or is given a credential under this
    /// entry is held to, or none where the entry reads no credential.
    pub const fn origin(self) -> Option<OriginRule> {
        match self {
            Self::SignIn
            | Self::Setup
            | Self::Invite
            | Self::DeviceUnlock
            | Self::OAuthCallback => Some(OriginRule::Browser),
            Self::DeviceChannel
            | Self::WebhookSignature
            | Self::ChatSignature
            | Self::LinkAdmit => Some(OriginRule::Machine),
            Self::ShellAssets
            | Self::HomeProof
            | Self::ChannelPairing
            | Self::Health
            | Self::Telemetry => None,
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
        let entries = table["entries"].as_array().unwrap();
        let declared: Vec<_> = entries
            .iter()
            .map(|entry| (entry["name"].as_str().unwrap(), entry["origin"].as_str()))
            .collect();
        let named: Vec<_> = AdmissionEntry::ALL
            .iter()
            .map(|entry| (entry.name(), entry.origin().map(OriginRule::name)))
            .collect();
        assert_eq!(declared, named);
    }
}
