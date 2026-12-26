// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::{Admitted, Repeat};

use crate::Opus;
use crate::ops::{
    FileAccept, FileAcceptAnswer, FileDecline, FileDeclineAnswer, FileDelete, FileDeleteAnswer,
    FileHandlers, FileList, FileListAnswer, FileMove, FileMoveAnswer, FileOffer, FileOfferAnswer,
    FileOffers, FileOffersAnswer, FileRead, FileReadAnswer, FileWithdraw, FileWithdrawAnswer,
    FileWrite, FileWriteAnswer,
};

impl FileHandlers for Opus {
    fn accept(
        &self,
        call: Admitted<FileAccept>,
    ) -> BoxFuture<'_, Result<FileAcceptAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn decline(
        &self,
        call: Admitted<FileDecline>,
    ) -> BoxFuture<'_, Result<FileDeclineAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn delete(
        &self,
        call: Admitted<FileDelete>,
    ) -> BoxFuture<'_, Result<FileDeleteAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn list(&self, call: Admitted<FileList>) -> BoxFuture<'_, Result<FileListAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn r#move(&self, call: Admitted<FileMove>) -> BoxFuture<'_, Result<FileMoveAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn offer(&self, call: Admitted<FileOffer>) -> BoxFuture<'_, Result<FileOfferAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn offer_repeat(
        &self,
        call: Repeat<FileOffer>,
    ) -> BoxFuture<'_, Result<FileOfferAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn offers(
        &self,
        call: Admitted<FileOffers>,
    ) -> BoxFuture<'_, Result<FileOffersAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn read(&self, call: Admitted<FileRead>) -> BoxFuture<'_, Result<FileReadAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn withdraw(
        &self,
        call: Admitted<FileWithdraw>,
    ) -> BoxFuture<'_, Result<FileWithdrawAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn write(&self, call: Admitted<FileWrite>) -> BoxFuture<'_, Result<FileWriteAnswer, Refusal>> {
        let _ = call;
        todo!()
    }
}
