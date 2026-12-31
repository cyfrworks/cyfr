// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a release ships of Aqua, read from its seed folder: the soul and the
//! rules. `aqua.fill` gives them to each new athanor, and has an athanor that
//! was given an earlier release's follow this one (`Crew::seed`).

use std::io::Read;
use std::path::Path;

use prima::{Class, Reason, Refusal};

/// The longest a member of the crew is told, as `crew.set` takes it: a
/// person changes what was shipped by the same operation.
const MAX_TEXT_BYTES: u64 = 16 * 1024;

const UNREADABLE: Refusal = Refusal::new(
    Class::Corrupt,
    Reason::new("aqua_seed_unreadable"),
    "What this release ships of Aqua could not be read.",
);
const TOO_LARGE: Refusal = Refusal::new(
    Class::Corrupt,
    Reason::new("aqua_seed_too_large"),
    "What this release ships of Aqua is larger than it may be.",
);

/// What a release ships of Aqua, read whole and checked, and stored nowhere
/// yet.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Shipped {
    soul: String,
    rules: String,
}

impl Shipped {
    /// From the release's seed folder `root`: `aqua/aqua.md` and
    /// `aqua/rules.md`. A link refuses both, and so does one that says
    /// nothing.
    pub fn read(root: &Path) -> Result<Self, Refusal> {
        let root = root.join("aqua");
        let about = std::fs::symlink_metadata(&root).map_err(|_| UNREADABLE)?;
        if !about.is_dir() {
            return Err(UNREADABLE);
        }
        let soul = text(&root.join("aqua.md"))?;
        // Its settings stand before what it says. They name the tools of the
        // release that reads them there, and a revision keeps its own.
        let soul = soul.strip_prefix("---\n");
        let (_, soul) = soul
            .and_then(|it| it.split_once("\n---\n"))
            .ok_or(UNREADABLE)?;
        Ok(Self {
            soul: said(soul)?,
            rules: said(&text(&root.join("rules.md"))?)?,
        })
    }

    /// What a person's Aqua is told of who it is.
    pub fn soul(&self) -> &str {
        &self.soul
    }

    /// What every one of the crew is told besides.
    pub fn rules(&self) -> &str {
        &self.rules
    }
}

/// A file of text, of at most what one may be told. A link and a folder are no
/// file.
fn text(path: &Path) -> Result<String, Refusal> {
    let about = std::fs::symlink_metadata(path).map_err(|_| UNREADABLE)?;
    if !about.is_file() {
        return Err(UNREADABLE);
    }
    let opened = std::fs::File::open(path).map_err(|_| UNREADABLE)?;
    let mut bytes = Vec::new();
    let read = opened.take(MAX_TEXT_BYTES + 1).read_to_end(&mut bytes);
    if read.map_err(|_| UNREADABLE)? as u64 > MAX_TEXT_BYTES {
        return Err(TOO_LARGE);
    }
    String::from_utf8(bytes).map_err(|_| UNREADABLE)
}

/// What `text` says, without the empty lines around it. White space alone, in
/// any script, says nothing.
fn said(text: &str) -> Result<String, Refusal> {
    let says = !text.trim().is_empty();
    says.then(|| text.trim_matches('\n').to_owned())
        .ok_or(UNREADABLE)
}
