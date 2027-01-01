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
    faces: Faces,
}

/// What a face is chosen from: the names of the parts and the colours of the
/// set a release ships, in the scroll every athanor begins with. The home
/// holds a choice to them as it is written, and reads no drawing.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Faces {
    /// The colours of a character, by their names.
    palettes: Vec<String>,
    /// The lights of what is lit, by their names.
    glows: Vec<String>,
    /// The colours a part's own two may be, by their names.
    swatches: Vec<String>,
    /// Each slot with the names of its parts, in the set's order.
    slots: Vec<(String, Vec<String>)>,
}

impl Faces {
    pub fn has_palette(&self, name: &str) -> bool {
        self.palettes.iter().any(|it| it == name)
    }

    pub fn has_glow(&self, name: &str) -> bool {
        self.glows.iter().any(|it| it == name)
    }

    pub fn has_swatch(&self, name: &str) -> bool {
        self.swatches.iter().any(|it| it == name)
    }

    /// Whether the slot `slot` is there, and holds `part`.
    pub fn has_part(&self, slot: &str, part: &str) -> bool {
        let held = self.slots.iter().find(|(name, _)| name == slot);
        held.is_some_and(|(_, parts)| parts.iter().any(|it| it == part))
    }

    /// Where `slot` stands among the set's, and after them all one it has
    /// not.
    pub fn place(&self, slot: &str) -> usize {
        let at = self.slots.iter().position(|(name, _)| name == slot);
        at.unwrap_or(self.slots.len())
    }

    /// A set by what it names, for whoever has no seed folder.
    pub fn of(
        palettes: &[&str],
        glows: &[&str],
        swatches: &[&str],
        slots: &[(&str, &[&str])],
    ) -> Self {
        let all = |of: &[&str]| of.iter().map(|it| (*it).to_owned()).collect();
        let slots = slots
            .iter()
            .map(|(slot, parts)| ((*slot).to_owned(), all(parts)));
        Self {
            palettes: all(palettes),
            glows: all(glows),
            swatches: all(swatches),
            slots: slots.collect(),
        }
    }

    /// From the release's seed folder: the set of the scroll at
    /// `entries/local/s/cyfr/<its one version>/skills/avatars`. A release
    /// without that scroll has no face to choose. A link anywhere on the
    /// way refuses it, as what is told of Aqua is refused.
    fn read(root: &Path) -> Result<Self, Refusal> {
        let is_folder = |path: &Path| std::fs::symlink_metadata(path).map(|it| it.is_dir());
        let scroll = root.join("entries/local/s/cyfr");
        let Ok(versions) = std::fs::read_dir(&scroll) else {
            return Ok(Self::default());
        };
        let versions: Result<Vec<_>, _> = versions.collect();
        let versions = versions.map_err(|_| UNREADABLE)?;
        let [version] = versions.as_slice() else {
            return Err(UNREADABLE);
        };
        let folder = version.path().join("skills/avatars");
        match is_folder(&folder) {
            Err(_) => return Ok(Self::default()),
            Ok(false) => return Err(UNREADABLE),
            Ok(true) => {}
        }
        let set: serde_json::Value =
            serde_json::from_str(&bounded(&folder.join("set.json"), MAX_SET_BYTES)?)
                .map_err(|_| UNREADABLE)?;
        // Each is said by a name, and a colour is six hexadecimal digits.
        let named = |of: &serde_json::Value, by: &str, coloured: bool| {
            let all = of.as_array().ok_or(UNREADABLE)?.iter();
            let one = |it: &serde_json::Value| {
                let is_coloured = !coloured || it["colour"].as_str().is_some_and(is_colour);
                let name = it[by].as_str().filter(|name| is_part(name) && is_coloured);
                name.map(str::to_owned).ok_or(UNREADABLE)
            };
            all.map(one).collect::<Result<Vec<String>, Refusal>>()
        };
        let mut slots = Vec::new();
        for slot in named(&set["slots"], "slot", false)? {
            if !is_folder(&folder.join(&slot)).map_err(|_| UNREADABLE)? {
                return Err(UNREADABLE);
            }
            let mut parts = Vec::new();
            let held = std::fs::read_dir(folder.join(&slot)).map_err(|_| UNREADABLE)?;
            for file in held.take(MAX_PARTS + 1) {
                let file = file.map_err(|_| UNREADABLE)?;
                if !file.file_type().is_ok_and(|it| it.is_file()) {
                    return Err(UNREADABLE);
                }
                let file = file.file_name();
                let part = file.to_str().and_then(|it| it.strip_suffix(".svg"));
                parts.push(part.filter(|it| is_part(it)).ok_or(UNREADABLE)?.to_owned());
            }
            if parts.len() > MAX_PARTS {
                return Err(TOO_LARGE);
            }
            parts.sort();
            slots.push((slot, parts));
        }
        Ok(Self {
            palettes: named(&set["palette"]["choices"], "name", false)?,
            glows: named(&set["arcane"]["swatches"], "name", true)?,
            swatches: named(&set["swatches"], "name", true)?,
            slots,
        })
    }
}

/// The most a set's record is, and the most parts a slot holds.
const MAX_SET_BYTES: u64 = 64 * 1024;
const MAX_PARTS: usize = 200;

/// A name a set gives a slot, a part or a character's colours.
pub fn is_part(name: &str) -> bool {
    let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-';
    (1..=64).contains(&name.len()) && name.bytes().all(plain)
}

/// A colour as a set writes one.
fn is_colour(colour: &str) -> bool {
    let digit = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
    colour.len() == 7 && colour.starts_with('#') && colour.bytes().skip(1).all(digit)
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
            faces: Faces::read(root.parent().unwrap_or(&root))?,
        })
    }

    /// What a face may be chosen from.
    pub fn faces(&self) -> &Faces {
        &self.faces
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
    bounded(path, MAX_TEXT_BYTES)
}

/// A file of text of at most `most` bytes.
fn bounded(path: &Path, most: u64) -> Result<String, Refusal> {
    let about = std::fs::symlink_metadata(path).map_err(|_| UNREADABLE)?;
    if !about.is_file() {
        return Err(UNREADABLE);
    }
    let opened = std::fs::File::open(path).map_err(|_| UNREADABLE)?;
    let mut bytes = Vec::new();
    let read = opened.take(most + 1).read_to_end(&mut bytes);
    if read.map_err(|_| UNREADABLE)? as u64 > most {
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
