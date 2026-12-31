// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The listener a connection came in by is not changed once it is said.

use prima::{AcceptedIngress, Ingress, Peer};

fn main() {
    let mut accepted = AcceptedIngress::seal(Ingress::Tunnel, Peer::Process { uid: 0 }, ());
    accepted.ingress = Ingress::Loopback;
}
