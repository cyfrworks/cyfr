// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::{Admitted, Repeat};

use crate::Opus;
use crate::ops::{WebhookCreate, WebhookCreateAnswer, WebhookHandlers};

impl WebhookHandlers for Opus {
    fn create(
        &self,
        call: Admitted<WebhookCreate>,
    ) -> BoxFuture<'_, Result<WebhookCreateAnswer, Refusal>> {
        Box::pin(async move { self.webhooks().create(call).await })
    }

    fn create_repeat(
        &self,
        call: Repeat<WebhookCreate>,
    ) -> BoxFuture<'_, Result<WebhookCreateAnswer, Refusal>> {
        Box::pin(async move { self.webhooks().was_created(call).await })
    }
}
