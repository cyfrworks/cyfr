// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How the home is set up.

use arca::Lane;
use prima::identity::grammar::Home;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal};

use crate::ops::{
    SettingsGet, SettingsGetAnswer, SettingsHandlers, SettingsUpdate, SettingsUpdateAnswer,
    SettingsWays, SettingsWaysAnswer,
};
use crate::settings::Settings;
use crate::{Admitted, Sanctum};

const CHANGED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("settings_changed"),
    "Someone else changed the settings in the meantime. Look at them again.",
);

impl SettingsHandlers for Sanctum {
    fn ways(
        &self,
        call: Admitted<SettingsWays>,
    ) -> BoxFuture<'_, Result<SettingsWaysAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            drop(call.enter(tx)?);
            let opened = core.ways.opened();
            let address = |home: &Option<Home>| home.as_ref().map(|it| it.as_str().to_owned());
            Ok(SettingsWaysAnswer::Ways {
                app: opened.app.is_some(),
                browser: address(&opened.browser),
                network: address(&opened.network),
            })
        }))
    }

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
