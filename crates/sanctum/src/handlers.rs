// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations and streams Sanctum owns.

use prima::task::BoxFuture;
use prima::{Refusal, Seq};

use crate::ops::{
    ChannelHandlers, ChannelPair, ChannelPairAnswer, SystemCards, SystemHandlers, SystemSettle,
    SystemSettleAnswer, VaultHandlers, VaultIntake, VaultIntakeAnswer, VaultPut, VaultPutAnswer,
};
use crate::{Admitted, Event, Grant, Repeat, Sanctum, Source, ops};

impl VaultHandlers for Sanctum {
    fn intake(
        &self,
        call: Admitted<VaultIntake>,
    ) -> BoxFuture<'_, Result<VaultIntakeAnswer, Refusal>> {
        todo!()
    }

    fn put(&self, call: Admitted<VaultPut>) -> BoxFuture<'_, Result<VaultPutAnswer, Refusal>> {
        todo!()
    }

    fn put_repeat(&self, call: Repeat<VaultPut>) -> BoxFuture<'_, Result<VaultPutAnswer, Refusal>> {
        todo!()
    }
}

impl ChannelHandlers for Sanctum {
    fn pair(
        &self,
        call: Admitted<ChannelPair>,
    ) -> BoxFuture<'_, Result<ChannelPairAnswer, Refusal>> {
        todo!()
    }

    fn pair_repeat(
        &self,
        call: Repeat<ChannelPair>,
    ) -> BoxFuture<'_, Result<ChannelPairAnswer, Refusal>> {
        todo!()
    }
}

impl SystemHandlers for Sanctum {
    fn settle(
        &self,
        call: Admitted<SystemSettle>,
    ) -> BoxFuture<'_, Result<SystemSettleAnswer, Refusal>> {
        todo!()
    }

    fn settle_repeat(
        &self,
        call: Repeat<SystemSettle>,
    ) -> BoxFuture<'_, Result<SystemSettleAnswer, Refusal>> {
        todo!()
    }

    fn cards(
        &self,
        grant: Grant<SystemCards>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<ops::system::Card>>, Refusal>> {
        todo!()
    }
}
