// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How the home is set up.

use arca::Lane;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal};

use crate::ops::{
    SettingsGet, SettingsGetAnswer, SettingsHandlers, SettingsUpdate, SettingsUpdateAnswer,
};
use crate::settings::Settings;
use crate::{Admitted, Sanctum};

const CHANGED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("settings_changed"),
    "Someone changed the settings meanwhile. Look again.",
);

impl SettingsHandlers for Sanctum {
    fn get(
        &self,
        call: Admitted<SettingsGet>,
    ) -> BoxFuture<'_, Result<SettingsGetAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            drop(call.enter(tx)?);
            let Settings { caps, revision } = Settings::of(&core.rows(tx))?;
            Ok(SettingsGetAnswer::Settings { caps, revision })
        }))
    }

    fn update(
        &self,
        call: Admitted<SettingsUpdate>,
    ) -> BoxFuture<'_, Result<SettingsUpdateAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            drop(call.enter(tx)?);
            let rows = core.rows_mut(tx);
            // Whoever changes them read them as they are now.
            if Settings::of(&rows)?.revision != call.args().revision {
                return Err(CHANGED);
            }
            let revision = Settings::keep(&rows, &call.args().caps)?;
            Ok(SettingsUpdateAnswer::Updated { revision })
        }))
    }
}
