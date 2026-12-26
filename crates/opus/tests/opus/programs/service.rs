// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home and the service that runs its programs do about each other:
//! leases, another start of either, and what one owes the other.

use opus::testkit::locus::backends::client::Controller;
use opus::testkit::locus::backends::client_of;

use super::*;

impl Home {
    /// This opening of the home, as the service hears it.
    fn controller(&self) -> Controller {
        let store = self.sanctum.store();
        Controller {
            generation: store.generation().get(),
            opening: store.activation().to_string(),
            boot: self.backends.boot(),
        }
    }

    /// Every folder the service has, asked for as the home asks.
    pub(super) async fn folders(&self) -> Vec<String> {
        let client = client_of(&self.locus).unwrap();
        let homes = client.homes(&self.controller()).await.unwrap();
        homes.into_iter().map(|it| it.home_id).collect()
    }

    /// Waits until the service has these folders and no other.
    pub(super) async fn until_folders(&self, expected: &[&str]) {
        while self.folders().await != expected {
            tokio::task::yield_now().await;
        }
    }
}
