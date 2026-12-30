// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person's files may be called, what a write of one comes to, where
//! an offer and a receipt go from where they are, and which folder an
//! accepted file lands in.
//!
//! ```text
//! offer    offered ─► accepted | declined | withdrawn | ended
//! receipt  received ─► published ─► completed
//! ```

use prima::OfferId;

/// Where every file of a person's is.
const ROOT: &str = "data/";
/// The most bytes one name of a path has, how many names a path has, and the
/// most bytes it comes to.
const MAX_NAME_BYTES: usize = 240;
const MAX_NAMES: usize = 32;
const MAX_PATH_BYTES: usize = 1_024;

/// The most bytes one file has.
pub(crate) const MAX_FILE_BYTES: u64 = 20_000_000;
/// The most files one athanor has. A person's storage is counted in bytes,
/// and an empty file has none.
pub(crate) const MAX_FILES: u64 = 100_000;

/// Whether `name` says what it is to whoever reads it: it is no step to
/// another folder, separates nothing, and holds nothing that is not shown as
/// it is written. Another person is offered files by their names.
fn is_name(name: &str) -> bool {
    let hides = |c: char| {
        // Unicode's bidirectional controls (UAX #9 §2) have what is around
        // them read in another order.
        c.is_control()
            || matches!(
                c,
                '\u{61c}'
                    | '\u{200e}'
                    | '\u{200f}'
                    | '\u{202a}'..='\u{202e}'
                    | '\u{2066}'..='\u{2069}'
            )
    };
    (1..=MAX_NAME_BYTES).contains(&name.len())
        && name != "."
        && name != ".."
        && !name.contains('\\')
        && !name.contains(hides)
}

/// Whether `path` names something under `data/`. It has no `/` at its end.
fn is_path(path: &str) -> bool {
    path.len() <= MAX_PATH_BYTES
        && path.split('/').count() <= MAX_NAMES
        && path
            .strip_prefix(ROOT)
            .is_some_and(|below| below.split('/').all(is_name))
}

/// The path of a file: `data/notes/today.md`.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct FilePath {
    text: String,
}

/// The path of a folder, which ends in `/`: `data/notes/`, or `data/` for all
/// there is.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct FolderPath {
    text: String,
}

prima::lengths_only! {
    FilePath { text }
    FolderPath { text }
}

/// A file or a folder.
#[derive(Clone, PartialEq, Eq)]
pub(crate) enum Path {
    File(FilePath),
    Folder(FolderPath),
}

impl FilePath {
    pub(crate) fn parse(text: &str) -> Option<Self> {
        is_path(text).then(|| Self {
            text: text.to_owned(),
        })
    }

    pub(crate) fn as_str(&self) -> &str {
        &self.text
    }

    /// Everything before its name, with the `/`.
    pub(crate) fn folder(&self) -> &str {
        let name = self.name().len();
        &self.text[..self.text.len() - name]
    }

    pub(crate) fn name(&self) -> &str {
        self.text.rsplit('/').next().unwrap_or_default()
    }

    /// What every folder it is in would be called as a file. None of them is
    /// one, or it could not be there.
    pub(crate) fn above(&self) -> impl Iterator<Item = &str> {
        let ends = self.text.match_indices('/').map(|(at, _)| at);
        ends.skip(1).map(|end| &self.text[..end])
    }

    /// Every folder it is in, the nearest first, but for `data/`: nobody chose
    /// what that is called.
    pub(crate) fn folders(&self) -> impl Iterator<Item = &str> {
        let ends = self.text.rmatch_indices('/').map(|(at, _)| at);
        ends.map(|end| &self.text[..=end])
            .take_while(|folder| *folder != ROOT)
    }

    /// What it would be called as a folder.
    pub(crate) fn as_folder(&self) -> FolderPath {
        FolderPath {
            text: format!("{}/", self.text),
        }
    }

    /// What a yes for good to something done to it is for: the folder it is
    /// in, with everything there. One directly in `data/` is by itself, so
    /// that no one yes is for all there is.
    pub(crate) fn allowed_with(&self) -> &str {
        match self.folder() {
            ROOT => &self.text,
            folder => folder,
        }
    }
}

impl FolderPath {
    pub(crate) fn parse(text: &str) -> Option<Self> {
        let named = text.strip_suffix('/');
        (text == ROOT || named.is_some_and(is_path)).then(|| Self {
            text: text.to_owned(),
        })
    }

    pub(crate) fn as_str(&self) -> &str {
        &self.text
    }

    /// What it would be called as a file. None for `data/`, which nothing
    /// else can be called.
    pub(crate) fn as_file(&self) -> Option<FilePath> {
        self.text.strip_suffix('/').and_then(FilePath::parse)
    }

    /// The file called `name` directly in it.
    pub(crate) fn file(&self, name: &str) -> Option<FilePath> {
        FilePath::parse(&format!("{}{name}", self.text))
    }

    /// What comes after everything in it: every path that begins with it is
    /// before this.
    pub(crate) fn end(&self) -> String {
        past(&self.text)
    }

    /// `path`, which is in this folder, where it is once the folder is `to`.
    pub(crate) fn moved(&self, path: &str, to: &Self) -> Option<FilePath> {
        let below = path.strip_prefix(self.as_str())?;
        FilePath::parse(&format!("{}{below}", to.as_str()))
    }
}

/// The first text after every one that begins with `folder`, which ends in
/// `/`.
pub(crate) fn past(folder: &str) -> String {
    let named = folder.strip_suffix('/').unwrap_or(folder);
    // It is the next character after a `/`.
    format!("{named}0")
}

impl Path {
    pub(crate) fn parse(text: &str) -> Option<Self> {
        if text.ends_with('/') {
            FolderPath::parse(text).map(Self::Folder)
        } else {
            FilePath::parse(text).map(Self::File)
        }
    }

    /// What a yes for good to something done to it is for: of a folder,
    /// itself.
    pub(crate) fn allowed_with(&self) -> &str {
        match self {
            Self::File(path) => path.allowed_with(),
            Self::Folder(folder) => folder.as_str(),
        }
    }
}

/// From where a file or a folder is to where it is to be: another place of
/// its own kind.
#[derive(Clone, PartialEq, Eq)]
pub(crate) enum Way {
    File(FilePath, FilePath),
    Folder(FolderPath, FolderPath),
}

impl Way {
    pub(crate) fn parse(path: &str, to: &str) -> Option<Self> {
        match (Path::parse(path)?, Path::parse(to)?) {
            (Path::File(path), Path::File(to)) => Some(Self::File(path, to)),
            (Path::Folder(folder), Path::Folder(to)) => Some(Self::Folder(folder, to)),
            (Path::File(_), Path::Folder(_)) | (Path::Folder(_), Path::File(_)) => None,
        }
    }

    /// What a yes for good is for at each of its two places.
    pub(crate) fn allowed_with(&self) -> [&str; 2] {
        match self {
            Self::File(path, to) => [path, to].map(FilePath::allowed_with),
            Self::Folder(folder, to) => [folder, to].map(FolderPath::as_str),
        }
    }
}

/// What a write comes to where a file stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Met {
    Writes,
    /// The file has exactly this already, as after the same write before.
    Repeats,
    /// It is another than was seen.
    Changed,
}

/// What a write comes to where a file is at the revision `stands`, or at 0
/// where there is none, for whoever changed it from `seen`. `same` says that
/// it has already what would be written.
pub(crate) fn met(stands: u64, same: bool, seen: Option<u64>) -> Met {
    if same {
        Met::Repeats
    } else if seen.is_none_or(|seen| seen == stands) {
        Met::Writes
    } else {
        Met::Changed
    }
}

/// What adding to a file's end comes to, before its bytes are looked at.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Behind {
    Writes,
    /// It is there already if the file ends in it.
    There,
    Changed,
}

/// What `more` bytes behind the first `behind` come to, for a file of `size`
/// bytes or for one that is not there.
pub(crate) fn behind(size: Option<u64>, behind: u64, more: u64) -> Behind {
    match size {
        None if behind == 0 => Behind::Writes,
        Some(size) if behind.checked_add(more) == Some(size) => Behind::There,
        Some(size) if size == behind => Behind::Writes,
        None | Some(_) => Behind::Changed,
    }
}

/// Where an offer is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum OfferState {
    /// It waits for its recipient.
    Offered,
    Accepted,
    Declined,
    Withdrawn,
    /// Nobody ended it: its time came, or one of its two people left.
    Ended,
}

impl OfferState {
    const ALL: [Self; 5] = [
        Self::Offered,
        Self::Accepted,
        Self::Declined,
        Self::Withdrawn,
        Self::Ended,
    ];

    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Offered => "offered",
            Self::Accepted => "accepted",
            Self::Declined => "declined",
            Self::Withdrawn => "withdrawn",
            Self::Ended => "ended",
        }
    }

    pub(crate) fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|state| state.name() == name)
    }

    /// How it stands for whoever looks, whatever its row says still: one that
    /// is `over` waits for nobody.
    pub(crate) const fn stands(self, over: bool) -> Self {
        match self {
            Self::Offered if over => Self::Ended,
            stands => stands,
        }
    }

    /// Whether it goes to `next`, true, or is there already, false. None
    /// where it went elsewhere, and stays.
    pub(crate) fn goes(self, next: Self) -> Option<bool> {
        if self == next {
            Some(false)
        } else {
            (self == Self::Offered).then_some(true)
        }
    }
}

/// Where a file is on its way from whoever offered it to its place.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ReceiptState {
    /// It is its recipient's, in a copy of their own.
    Received,
    /// It is in its place, and the copy is held still.
    Published,
    Completed,
}

impl ReceiptState {
    const ALL: [Self; 3] = [Self::Received, Self::Published, Self::Completed];

    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Received => "received",
            Self::Published => "published",
            Self::Completed => "completed",
        }
    }

    pub(crate) fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|state| state.name() == name)
    }

    /// Whether whoever looks finds the file in its place.
    pub(crate) const fn landed(self) -> bool {
        matches!(self, Self::Published | Self::Completed)
    }
}

/// How many folders are tried for one accepted file.
pub(crate) const PLACES: u64 = 100;

/// The folder under `folder` that the files of `offer` go to: the first is
/// the offer's own, and each after it is numbered from 2.
pub(crate) fn landing(folder: &FolderPath, offer: OfferId, place: u64) -> Option<FolderPath> {
    let folder = folder.as_str();
    FolderPath::parse(&match place {
        0 | 1 => format!("{folder}{offer}/"),
        place => format!("{folder}{offer}-{place}/"),
    })
}

/// The first place from `from` on that `fits`.
pub(crate) fn first<E>(
    from: u64,
    mut fits: impl FnMut(u64) -> Result<bool, E>,
) -> Result<Option<u64>, E> {
    for place in from..=PLACES {
        if fits(place)? {
            return Ok(Some(place));
        }
    }
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_yes_for_good_is_for_the_folder_a_file_is_in_and_never_for_all_there_is() {
        for (path, with) in [
            ("data/notes/today.md", "data/notes/"),
            ("data/notes/old/a.md", "data/notes/old/"),
            ("data/today.md", "data/today.md"),
            ("data/notes/", "data/notes/"),
        ] {
            assert_eq!(Path::parse(path).unwrap().allowed_with(), with, "{path}");
        }
    }

    #[test]
    fn a_path_is_under_data_and_shown_as_it_is_written() {
        let long = "n".repeat(MAX_NAME_BYTES);
        let deep = format!("data{}", "/n".repeat(MAX_NAMES - 1));
        let far = format!("data/{long}/{long}/{long}/{long}/{}", "n".repeat(55));
        assert_eq!(far.len(), MAX_PATH_BYTES);
        for good in [
            "data/a",
            "data/notes/today.md",
            "data/100% sure.txt",
            "data/a..b",
            "data/.env",
            "data/ räksmörgås 🍤",
            &format!("data/{long}"),
            &deep,
            &far,
        ] {
            let file = FilePath::parse(good).unwrap();
            assert_eq!(file.as_str(), good);
            assert_eq!(format!("{}{}", file.folder(), file.name()), good);
            assert_eq!(file.as_folder().as_file(), Some(file));
            assert!(FolderPath::parse(good).is_none());
        }
        for bad in [
            "",
            "data",
            "data/",
            "/data/a",
            "notes/a",
            "datas/a",
            "data//a",
            "data/a/",
            "data/./a",
            "data/a/..",
            "data/../a",
            "data/a\\b",
            "data/a\nb",
            "data/a\0",
            "data/cod\u{202e}exe.txt",
            &format!("data/{long}n"),
            &format!("{deep}/n"),
            &format!("{far}n"),
        ] {
            assert!(FilePath::parse(bad).is_none(), "{bad:?}");
        }
        assert!(FolderPath::parse("data/").unwrap().as_file().is_none());
        assert!(FolderPath::parse("data/a/").is_some());
        for bad in ["", "/", "data", "data/a", "data//", "notes/", "data/../"] {
            assert!(FolderPath::parse(bad).is_none(), "{bad:?}");
        }
        assert!(matches!(Path::parse("data/a"), Some(Path::File(_))));
        assert!(matches!(Path::parse("data/a/"), Some(Path::Folder(_))));
    }

    #[test]
    fn a_folder_begins_what_is_in_it_and_ends_before_what_is_not() {
        let file = FilePath::parse("data/a/b/c").unwrap();
        let above: Vec<_> = file.above().collect();
        assert_eq!(above, ["data/a", "data/a/b"]);
        let folder = FolderPath::parse("data/a/").unwrap();
        let end = folder.end();
        for (path, within) in [
            ("data/a/b", true),
            ("data/a/\u{10ffff}", true),
            ("data/a-b", false),
            ("data/a", false),
            ("data/a0", false),
            ("data/ab", false),
        ] {
            let held = path > folder.as_str() && path < end.as_str();
            assert_eq!(held, within, "{path}");
        }
        let to = FolderPath::parse("data/z/").unwrap();
        let moved = folder.moved("data/a/b/c", &to).unwrap();
        assert_eq!(moved.as_str(), "data/z/b/c");
        assert!(folder.moved("data/ab", &to).is_none());
        let deep = FolderPath::parse(&format!("data{}/", "/n".repeat(MAX_NAMES - 2))).unwrap();
        assert!(folder.moved("data/a/b", &deep).is_some());
        assert!(folder.moved("data/a/b/c", &deep).is_none());
    }

    #[test]
    fn a_write_asked_again_is_the_one_that_was_made() {
        // A new file, or whatever is there, or the one that was seen.
        assert_eq!(met(0, false, None), Met::Writes);
        assert_eq!(met(0, false, Some(0)), Met::Writes);
        assert_eq!(met(4, false, None), Met::Writes);
        assert_eq!(met(4, false, Some(4)), Met::Writes);
        // Another than was seen, one that is there though it was new, and one
        // that is gone.
        assert_eq!(met(4, false, Some(3)), Met::Changed);
        assert_eq!(met(4, false, Some(0)), Met::Changed);
        assert_eq!(met(0, false, Some(3)), Met::Changed);
        // The answer was lost, and the write was not.
        assert_eq!(met(5, true, Some(4)), Met::Repeats);
        assert_eq!(met(5, true, None), Met::Repeats);
    }

    #[test]
    fn what_goes_behind_a_file_is_there_once() {
        assert_eq!(behind(None, 0, 5), Behind::Writes);
        assert_eq!(behind(None, 0, 0), Behind::Writes);
        assert_eq!(behind(None, 5, 5), Behind::Changed);
        assert_eq!(behind(Some(5), 5, 5), Behind::Writes);
        assert_eq!(behind(Some(10), 5, 5), Behind::There);
        assert_eq!(behind(Some(5), 0, 5), Behind::There);
        assert_eq!(behind(Some(5), 5, 0), Behind::There);
        for other in [0, 4, 6, 9, 11] {
            assert_eq!(behind(Some(other), 5, 5), Behind::Changed, "{other}");
        }
        assert_eq!(behind(Some(5), u64::MAX, 1), Behind::Changed);
    }

    #[test]
    fn an_offer_ends_once_and_stays_as_it_did() {
        use OfferState::{Accepted, Declined, Ended, Offered, Withdrawn};
        for next in [Accepted, Declined, Withdrawn, Ended] {
            assert_eq!(Offered.goes(next), Some(true));
            for other in [Accepted, Declined, Withdrawn, Ended] {
                let again = (other == next).then_some(false);
                assert_eq!(next.goes(other), again, "{next:?} {other:?}");
            }
            assert_eq!(next.goes(Offered), None);
            // Its time does not change how it ended.
            assert_eq!(next.stands(true), next);
        }
        assert_eq!(
            (Offered.stands(false), Offered.stands(true)),
            (Offered, Ended)
        );
        for state in OfferState::ALL {
            assert_eq!(OfferState::from_name(state.name()), Some(state));
        }
        assert_eq!(OfferState::from_name("expired"), None);
    }

    #[test]
    fn a_receipt_is_in_its_place_from_when_it_is_published() {
        for (state, landed) in [
            (ReceiptState::Received, false),
            (ReceiptState::Published, true),
            (ReceiptState::Completed, true),
        ] {
            assert_eq!(state.landed(), landed);
            assert_eq!(ReceiptState::from_name(state.name()), Some(state));
        }
        assert_eq!(ReceiptState::from_name("failed"), None);
    }

    #[test]
    fn accepted_files_land_in_a_folder_of_the_offer_s_own() {
        let offer = OfferId::mint(1, [1; 10]);
        let folder = FolderPath::parse("data/inbox/").unwrap();
        let at = |place| landing(&folder, offer, place).unwrap().text;
        assert_eq!(at(1), format!("data/inbox/{offer}/"));
        assert_eq!(at(2), format!("data/inbox/{offer}-2/"));
        assert_eq!(at(PLACES), format!("data/inbox/{offer}-100/"));
        let taken = |free: u64| move |place| Ok::<_, ()>(place >= free);
        assert_eq!(first(1, taken(1)), Ok(Some(1)));
        assert_eq!(first(1, taken(3)), Ok(Some(3)));
        assert_eq!(first(4, taken(3)), Ok(Some(4)));
        assert_eq!(first(1, taken(PLACES + 1)), Ok(None));
        assert_eq!(first(1, |_| Err::<bool, _>("unread")), Err("unread"));
    }
}
