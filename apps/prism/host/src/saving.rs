// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A file of a home's on its way to the disk of its person. The host reads it
//! of the home itself, so that what is saved is never the application's word,
//! and hands it on only once it is whole and of one revision.

use prima::json::{Value, object};
use prima::{Class, GateRejection, b64};

use crate::bridge::{MAX_DOWNLOAD_BYTES, Saved};
use crate::refusals::refused;
use crate::sync::frame::unreadable;
use crate::system::page::Fact;
use crate::wire::{Fields, Raw};

/// What the home said of the file with its first piece.
#[derive(PartialEq, Eq)]
struct Said {
    name: String,
    size: u64,
    /// What is attached to a message never changes, and has none.
    revision: Option<u64>,
}

pub struct Saving {
    of: Saved,
    said: Option<Said>,
    bytes: Vec<u8>,
}

/// One piece, as a home answers it.
struct Piece {
    said: Said,
    bytes: Vec<u8>,
    next: Option<u64>,
}

impl Saving {
    pub const fn new(of: Saved) -> Self {
        Self {
            of,
            said: None,
            bytes: Vec::new(),
        }
    }

    /// The call that reads the next piece, or none where all of it is here.
    pub fn next(&self) -> Option<(&'static str, Value)> {
        let from = self.bytes.len() as u64;
        if self.said.as_ref().is_some_and(|said| said.size == from) {
            return None;
        }
        let (operation, mut of) = match &self.of {
            Saved::File { path } => ("file.read", object([("path", path.as_str().into())])),
            Saved::Attachment {
                thread,
                message,
                index,
            } => (
                "message.attachment",
                object([
                    ("thread", thread.to_string().as_str().into()),
                    ("message", message.to_string().as_str().into()),
                    ("index", (*index).into()),
                ]),
            ),
        };
        if let (Value::Object(members), true) = (&mut of, from > 0) {
            members.insert("from".to_owned(), from.into());
        }
        Some((operation, of))
    }

    /// Takes the piece that was read.
    pub fn take(&mut self, answer: &Raw) -> Result<(), GateRejection> {
        let piece = self.piece(&answer.value()).ok_or_else(unreadable)?;
        if piece.said.size > MAX_DOWNLOAD_BYTES {
            return Err(refused(
                Class::InvalidArgument,
                "too_large",
                "That file is over 64 MB, more than this app saves.",
            ));
        }
        if self.said.as_ref().is_some_and(|said| *said != piece.said) {
            return Err(refused(
                Class::Conflict,
                "file_changed",
                "That file changed while it was read. Try again.",
            ));
        }
        let had = self.bytes.len();
        self.bytes.extend_from_slice(&piece.bytes);
        // Each begins where the one before ended, and the last ends the file.
        let here = self.bytes.len() as u64;
        let follows = match piece.next {
            Some(next) => next == here && self.bytes.len() > had && here < piece.said.size,
            None => here == piece.said.size,
        };
        if !follows {
            return Err(unreadable());
        }
        self.said = Some(piece.said);
        Ok(())
    }

    fn piece(&self, answer: &Value) -> Option<Piece> {
        let answer = Fields::of(answer, "answer").ok()?;
        let answer = answer.only("answer", &["piece"], &[]).ok()?;
        let piece = Fields::of(answer.get("piece")?, "piece").ok()?;
        let base64 = |fields: &Fields<'_>| b64::decode(fields.get("base64")?.as_text()?);
        let (name, revision, bytes) = match &self.of {
            Saved::File { path } => {
                let all = ["revision", "size", "content"];
                piece.only("piece", &all, &["next"]).ok()?;
                let content = Fields::of(piece.get("content")?, "content").ok()?;
                let bytes = if let Some(text) = content.get("text") {
                    content.only("content", &["text"], &[]).ok()?;
                    text.as_text()?.as_bytes().to_vec()
                } else {
                    content.only("content", &["base64"], &[]).ok()?;
                    base64(&content)?
                };
                let revision = piece.get("revision")?.as_integer()?;
                (path.as_str(), Some(revision), bytes)
            }
            Saved::Attachment { .. } => {
                let all = ["name", "media_type", "size", "base64"];
                piece.only("piece", &all, &["next"]).ok()?;
                (piece.get("name")?.as_text()?, None, base64(&piece)?)
            }
        };
        let next = match piece.get("next") {
            Some(next) => Some(next.as_integer()?),
            None => None,
        };
        Some(Piece {
            said: Said {
                name: name_of(name),
                size: piece.get("size")?.as_integer()?,
                revision,
            },
            bytes,
            next,
        })
    }

    /// What its person is asked with, once the home said it.
    pub fn facts(&self) -> Vec<Fact> {
        let Some(said) = &self.said else {
            return Vec::new();
        };
        let fact = |label: &str, value, untrusted| Fact {
            label: label.to_owned(),
            value,
            untrusted,
        };
        vec![
            fact("Name", said.name.clone(), true),
            fact("Size", weighs(said.size), false),
        ]
    }

    /// What it is saved as, unless its person says otherwise.
    pub fn name(&self) -> Option<&str> {
        self.said.as_ref().map(|said| &*said.name)
    }

    /// All of it, which is here once there is no next piece.
    pub fn whole(self) -> Vec<u8> {
        self.bytes
    }
}

/// The last name of `path`, with nothing in it that a screen or a disk reads
/// as more than letters.
pub fn name_of(path: &str) -> String {
    let last = path.rsplit('/').next().unwrap_or_default();
    let mut name = String::new();
    let trimmed = last.trim_start_matches(['.', ' ']);
    if trimmed.len() < last.len() {
        name.push('_');
    }
    let middle = trimmed.trim_end_matches(['.', ' ']);
    name.extend(middle.chars().map(|c| if is_letter(c) { c } else { '_' }));
    if middle.len() < trimmed.len() {
        name.push('_');
    }
    if name.is_empty() {
        name.push_str("file");
    }
    name
}

/// Whether `c` is seen, and is of a name on every disk. What nobody sees is
/// Unicode's format characters, and those it leaves to private use.
fn is_letter(c: char) -> bool {
    let is_hidden = matches!(
        c,
        '\u{ad}' | '\u{600}'..='\u{605}' | '\u{61c}' | '\u{6dd}' | '\u{70f}'
            | '\u{890}'..='\u{891}' | '\u{8e2}' | '\u{180e}' | '\u{200b}'..='\u{200f}'
            | '\u{202a}'..='\u{202e}' | '\u{2060}'..='\u{2064}' | '\u{2066}'..='\u{206f}'
            | '\u{feff}' | '\u{fff9}'..='\u{fffb}' | '\u{110bd}' | '\u{110cd}'
            | '\u{13430}'..='\u{1343f}' | '\u{1bca0}'..='\u{1bca3}'
            | '\u{1d173}'..='\u{1d17a}' | '\u{e0001}' | '\u{e0020}'..='\u{e007f}'
            | '\u{e000}'..='\u{f8ff}' | '\u{f0000}'..='\u{10fffd}'
    );
    let is_the_disks = matches!(c, '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|');
    !c.is_control() && !is_hidden && !is_the_disks
}

/// How much `size` bytes are, in words.
pub fn weighs(size: u64) -> String {
    let in_units = |unit: u64, name: &str| {
        let tenths = (size + unit / 20) / (unit / 10);
        format!("{}.{} {name}", tenths / 10, tenths % 10)
    };
    match size {
        1 => "1 byte".to_owned(),
        0..1_000 => format!("{size} bytes"),
        1_000..1_000_000 => in_units(1_000, "kB"),
        _ => in_units(1_000_000, "MB"),
    }
}

#[cfg(test)]
mod tests {
    use prima::{MessageId, ThreadId, ThreadRef};
    use serde_json::{Value as Json, json};

    use super::*;

    fn took(saving: &mut Saving, piece: Json) -> Result<(), String> {
        let answer = Raw::parse(&json!({"piece": piece}).to_string()).unwrap();
        let taken = saving.take(&answer);
        taken.map_err(|refusal| refusal.refusal().reason.as_str().to_owned())
    }

    fn file() -> Saving {
        let path = "data/a.bin".to_owned();
        Saving::new(Saved::File { path })
    }

    fn piece(revision: u64, size: u64, bytes: &[u8], next: Option<u64>) -> Json {
        let content = json!({"base64": b64::encode(bytes)});
        let mut piece = json!({"revision": revision, "size": size, "content": content});
        if let Some(next) = next {
            piece["next"] = next.into();
        }
        piece
    }

    #[test]
    fn a_file_is_read_to_its_end() {
        let mut saving = file();
        assert_eq!(took(&mut saving, piece(1, 3, b"\xff\0", Some(2))), Ok(()));
        let (op, args) = saving.next().unwrap();
        assert_eq!(
            (op, args.get("from").unwrap().as_integer()),
            ("file.read", Some(2))
        );
        assert_eq!(took(&mut saving, piece(1, 3, b"\n", None)), Ok(()));
        assert!(saving.next().is_none());
        assert_eq!(saving.whole(), b"\xff\0\n");
        // One with nothing in it is whole with its first piece.
        let mut saving = file();
        assert_eq!(took(&mut saving, piece(1, 0, b"", None)), Ok(()));
        assert!(saving.next().is_none());
    }

    #[test]
    fn what_is_attached_is_called_as_the_home_says() {
        let mut saving = Saving::new(Saved::Attachment {
            thread: ThreadRef::Own(ThreadId::mint(1, [1; 10])),
            message: MessageId::mint(1, [2; 10]),
            index: 1,
        });
        let (op, args) = saving.next().unwrap();
        assert_eq!(op, "message.attachment");
        assert_eq!(args.get("index").unwrap().as_integer(), Some(1));
        let piece = json!({"name": "../a.exe", "media_type": "text/plain", "size": 1,
            "base64": b64::encode(b"a")});
        assert_eq!(took(&mut saving, piece), Ok(()));
        assert_eq!(saving.name(), Some("a.exe"));
    }

    #[test]
    fn a_file_that_is_not_one_whole_is_none() {
        let most = MAX_DOWNLOAD_BYTES;
        assert_eq!(took(&mut file(), piece(1, most, b"a", Some(1))), Ok(()));
        let over = piece(1, most + 1, b"a", Some(1));
        assert_eq!(took(&mut file(), over), Err("too_large".to_owned()));
        let began = || {
            let mut saving = file();
            took(&mut saving, piece(1, 3, b"ab", Some(2))).unwrap();
            saving
        };
        for changed in [piece(2, 3, b"c", None), piece(1, 4, b"c", Some(3))] {
            assert_eq!(took(&mut began(), changed), Err("file_changed".to_owned()));
        }
        let unreadable = Err(unreadable().refusal().reason.as_str().to_owned());
        for (piece, why) in [
            (piece(1, 3, b"", None), "it ends before its end"),
            (piece(1, 3, b"cd", None), "it ends past it"),
            (piece(1, 3, b"", Some(2)), "it goes on from where it is"),
            (piece(1, 3, b"c", Some(3)), "there is more after its end"),
            (json!({"size": 3}), "it is no piece"),
        ] {
            assert_eq!(took(&mut began(), piece), unreadable, "{why}");
        }
    }
}
