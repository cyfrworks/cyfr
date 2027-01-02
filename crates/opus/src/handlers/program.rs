// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::task::BoxFuture;
use prima::{Refusal, Seq};
use sanctum::{Admitted, Event, Grant, Repeat, Source};

use crate::ops::{
    ProgramCreate, ProgramCreateAnswer, ProgramDelete, ProgramDeleteAnswer, ProgramEmpty,
    ProgramEmptyAnswer, ProgramErrors, ProgramErrorsAnswer, ProgramFolder, ProgramFolderAnswer,
    ProgramHandlers, ProgramInput, ProgramInputAnswer, ProgramInspect, ProgramInspectAnswer,
    ProgramInstall, ProgramInstallAnswer, ProgramList, ProgramListAnswer, ProgramModels,
    ProgramModelsAnswer, ProgramOutput, ProgramRefusals, ProgramRefusalsAnswer, ProgramSession,
    ProgramSessionAnswer, ProgramStatus, ProgramStatusAnswer, ProgramUpdate, ProgramUpdateAnswer,
    program,
};
use crate::{Acted, Opus, Programs};

impl From<Acted> for ProgramSessionAnswer {
    fn from(acted: Acted) -> Self {
        match acted {
            Acted::Opened(session, revision) => Self::Opened {
                session: session.to_string(),
                revision,
            },
            Acted::Closed(session) => Self::Closed {
                session: session.to_string(),
            },
        }
    }
}

impl ProgramHandlers for Opus {
    fn create(
        &self,
        call: Admitted<ProgramCreate>,
    ) -> BoxFuture<'_, Result<ProgramCreateAnswer, Refusal>> {
        Box::pin(async move {
            let made = self.programs().create(call).await?;
            Ok(ProgramCreateAnswer::Created(made))
        })
    }

    fn create_repeat(
        &self,
        call: Repeat<ProgramCreate>,
    ) -> BoxFuture<'_, Result<ProgramCreateAnswer, Refusal>> {
        Box::pin(self.sanctum.store().read(move |tx| {
            let made = Programs::changed(&call.read(tx)?, &call)?;
            Ok(ProgramCreateAnswer::Created(made))
        }))
    }

    fn delete(
        &self,
        call: Admitted<ProgramDelete>,
    ) -> BoxFuture<'_, Result<ProgramDeleteAnswer, Refusal>> {
        Box::pin(async move {
            let program = self.programs().delete(call).await?;
            Ok(ProgramDeleteAnswer::Deleted { program })
        })
    }

    fn empty(
        &self,
        call: Admitted<ProgramEmpty>,
    ) -> BoxFuture<'_, Result<ProgramEmptyAnswer, Refusal>> {
        Box::pin(async move {
            let program = self.programs().empty(call).await?;
            Ok(ProgramEmptyAnswer::Emptied { program })
        })
    }

    fn errors(
        &self,
        call: Admitted<ProgramErrors>,
    ) -> BoxFuture<'_, Result<ProgramErrorsAnswer, Refusal>> {
        Box::pin(async move { self.programs().errors(call).await })
    }

    fn folder(
        &self,
        call: Admitted<ProgramFolder>,
    ) -> BoxFuture<'_, Result<ProgramFolderAnswer, Refusal>> {
        Box::pin(async move { self.programs().folder(call).await })
    }

    fn input(
        &self,
        call: Admitted<ProgramInput>,
    ) -> BoxFuture<'_, Result<ProgramInputAnswer, Refusal>> {
        Box::pin(async move {
            self.programs().input(call).await?;
            Ok(ProgramInputAnswer::Taken {})
        })
    }

    fn inspect(
        &self,
        call: Admitted<ProgramInspect>,
    ) -> BoxFuture<'_, Result<ProgramInspectAnswer, Refusal>> {
        Box::pin(self.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            Programs::inspected(&rows, &call)
        }))
    }

    fn install(
        &self,
        call: Admitted<ProgramInstall>,
    ) -> BoxFuture<'_, Result<ProgramInstallAnswer, Refusal>> {
        Box::pin(async move { self.programs().install(call).await })
    }

    /// What it came to was said once and is kept nowhere.
    fn install_repeat(
        &self,
        call: Repeat<ProgramInstall>,
    ) -> BoxFuture<'_, Result<ProgramInstallAnswer, Refusal>> {
        drop(call);
        Box::pin(async { Err(Repeat::<ProgramInstall>::unanswerable()) })
    }

    fn list(
        &self,
        call: Admitted<ProgramList>,
    ) -> BoxFuture<'_, Result<ProgramListAnswer, Refusal>> {
        Box::pin(self.sanctum.store().read(move |tx| {
            let programs = Programs::listed(&tx.athanor(&call.enter(tx)?))?;
            Ok(ProgramListAnswer::Programs { programs })
        }))
    }

    fn models(
        &self,
        call: Admitted<ProgramModels>,
    ) -> BoxFuture<'_, Result<ProgramModelsAnswer, Refusal>> {
        Box::pin(async move { self.programs().told_models(call).await })
    }

    fn refusals(
        &self,
        call: Admitted<ProgramRefusals>,
    ) -> BoxFuture<'_, Result<ProgramRefusalsAnswer, Refusal>> {
        let opus = self.clone();
        Box::pin(self.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let (revision, refusals) = opus.programs().refusals(&rows, &call.args().program)?;
            Ok(ProgramRefusalsAnswer::Refusals { refusals, revision })
        }))
    }

    fn session(
        &self,
        call: Admitted<ProgramSession>,
    ) -> BoxFuture<'_, Result<ProgramSessionAnswer, Refusal>> {
        Box::pin(async move { Ok(self.programs().act(call).await?.into()) })
    }

    fn session_repeat(
        &self,
        call: Repeat<ProgramSession>,
    ) -> BoxFuture<'_, Result<ProgramSessionAnswer, Refusal>> {
        Box::pin(
            self.sanctum
                .store()
                .read(move |tx| Ok(Programs::opened(&call.read(tx)?, &call)?.into())),
        )
    }

    fn status(
        &self,
        call: Admitted<ProgramStatus>,
    ) -> BoxFuture<'_, Result<ProgramStatusAnswer, Refusal>> {
        Box::pin(async move { self.programs().told_status(call).await })
    }

    fn update(
        &self,
        call: Admitted<ProgramUpdate>,
    ) -> BoxFuture<'_, Result<ProgramUpdateAnswer, Refusal>> {
        Box::pin(async move {
            let made = self.programs().update(call).await?;
            Ok(ProgramUpdateAnswer::Updated(made))
        })
    }

    fn update_repeat(
        &self,
        call: Repeat<ProgramUpdate>,
    ) -> BoxFuture<'_, Result<ProgramUpdateAnswer, Refusal>> {
        Box::pin(self.sanctum.store().read(move |tx| {
            let made = Programs::changed(&call.read(tx)?, &call)?;
            Ok(ProgramUpdateAnswer::Updated(made))
        }))
    }

    fn output(
        &self,
        grant: Grant<ProgramOutput>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<program::Written>>, Refusal>> {
        Box::pin(async move { self.programs().output(grant, after).await })
    }
}
