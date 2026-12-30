// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How the home is set up, and the most it lets anyone have. One row holds
//! it, and a home nobody set anything in caps nothing.

use arca::StoreError;
use prima::Refusal;

use crate::ops::settings::Caps;
use crate::rows::SettingsRow;
use crate::tables::{Rows, RowsMut};

/// The home's settings as `rows` have them.
pub(crate) struct Settings {
    /// The most of each a person may have. One that is left out is not
    /// capped.
    pub(crate) caps: Caps,
    /// How often they changed.
    pub(crate) revision: u64,
}

const UNREAD: StoreError = StoreError::Corrupt {
    statement: "SETTINGS",
};

/// A home that caps nothing.
const fn uncapped() -> Caps {
    Caps {
        athanor_bytes: None,
        pairs_per_person: None,
        seats_per_thread: None,
        shared_threads_made: None,
    }
}

impl Settings {
    pub(crate) fn of(rows: &Rows<'_, '_>) -> Result<Self, StoreError> {
        let Some(row) = rows.settings()? else {
            return Ok(Self {
                caps: uncapped(),
                revision: 0,
            });
        };
        let caps = serde_json::from_str(&row.settings).map_err(|_| UNREAD)?;
        Ok(Self {
            caps,
            revision: row.revision,
        })
    }

    /// Keeps `caps` as the home's, one revision on.
    pub(crate) fn keep(rows: &RowsMut<'_, '_>, caps: &Caps) -> Result<u64, Refusal> {
        let revision = Self::of(rows)?.revision + 1;
        let settings = serde_json::to_string(caps).map_err(|_| StoreError::Internal)?;
        rows.put_settings(&SettingsRow { settings, revision })?;
        Ok(revision)
    }
}
