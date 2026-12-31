// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A connection is said to have come in by a listener through
//! `AcceptedIngress::seal` alone: its fields are nobody else's to write.

use prima::{AcceptedIngress, Ingress, Peer};

fn main() {
    let _forged = AcceptedIngress {
        ingress: Ingress::Loopback,
        peer: Peer::Process { uid: 0 },
        connection: (),
    };
}
