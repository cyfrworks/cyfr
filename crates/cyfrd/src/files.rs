// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Canvas copies of a person's files, which are Opus's. Neither names
//! the other, and this forwards between them and holds nothing of its own.

use std::sync::Arc;

use arca::AthanorRead;
use canvas::{FileAt, Files};
use opus::Opus;
use prima::Refusal;

pub(crate) struct PersonsFiles(pub(crate) Arc<Opus>);

impl Files for PersonsFiles {
    fn at(&self, rows: &AthanorRead<'_, '_>, path: &str) -> Result<FileAt, Refusal> {
        let opus::FileAt {
            blob,
            revision,
            size,
            drew_on,
        } = self.0.files().at(rows, path)?;
        Ok(FileAt {
            blob,
            revision,
            size,
            drew_on,
        })
    }
}
