// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How the home is set up.

use arca::Lane;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal};

use crate::door::administrator;
use crate::ops::{
    SettingsGet, SettingsGetAnswer, SettingsHandlers, SettingsUpdate, SettingsUpdateAnswer,
};
use crate::settings::Settings;
use crate::{Admitted, Sanctum};

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &[];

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
            administrator(&core, tx, &call)?;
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
            administrator(&core, tx, &call)?;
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
