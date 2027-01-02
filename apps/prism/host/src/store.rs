// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one file of what the device keeps (`kept`). It is read as the program starts, and
//! again where it could not be. It is written whole or not at all: a program that ends in
//! the middle leaves the one that was there.
//!
//! **What came of a write is what is there after it,** and not what one of its steps
//! said: a step may be done that says it was not. So wherever one fails it is read again
//! before anybody is told anything.
//!
//! **Where it can't be written,** one whose person wants no more what it has is set aside
//! under another name, which needs no room (`Kept::is_called_off_by`).

use std::io;
use std::sync::{Mutex, PoisonError};

use crate::kept::{Kept, There, Unread};

const FILE: &str = "kept.json";
/// Written beside it, and then put in its place.
const NEXT: &str = "kept.json.next";
/// What it is called once it is set aside. It counts where there is no other.
const ASIDE: &str = "kept.json.aside";

/// The folder that it is in, which is the system's to change.
pub trait Folder: Send + Sync {
    /// All that the file `name` has, or none where there is no such file.
    fn read(&self, name: &str) -> io::Result<Option<Vec<u8>>>;
    /// Writes a new file `name`, in the place of one there was. All of it is on the disk
    /// then.
    fn write(&self, name: &str, bytes: &[u8]) -> io::Result<()>;
    /// Has the file `of` go by the name `by` from now on, in the place of one that did.
    fn rename(&self, of: &str, by: &str) -> io::Result<()>;
    /// Takes the file `name` away, where there is one.
    fn remove(&self, name: &str) -> io::Result<()>;
}

pub struct Store<In> {
    folder: In,
    there: Mutex<There>,
}

impl<In: Folder> Store<In> {
    /// What is kept in `folder`: nothing yet, where there is no file. Of one that does
    /// not read nothing is taken, and it stands until the next is written.
    pub fn open(folder: In) -> (Self, Result<Kept, Unread>) {
        let there = Mutex::default();
        let store = Self { folder, there };
        let read = store.reads();
        (store, read)
    }

    /// The same as it is now, for a program that could not read it before.
    pub fn reads(&self) -> Result<Kept, Unread> {
        let mut there = self.there.lock().unwrap_or_else(PoisonError::into_inner);
        // Where the folder says nothing, what a write may have left is there still.
        let read = found(&self.folder).map_err(|_| Unread)?;
        *there = There::is(read.clone().unwrap_or_default());
        read
    }

    /// Keeps `kept` in the place of all before, and answers what is there then. Where it
    /// could not be written, the next start goes by what was there before. One that would
    /// let somebody in whom its person did not want in any more, or remove what is to
    /// stay, is set aside, and where the disk takes not even that its person is told.
    pub fn keep(&self, kept: &Kept) -> There {
        // It is held while the file is written: what is written last is what was kept
        // last.
        let mut there = self.there.lock().unwrap_or_else(PoisonError::into_inner);
        *there = self.writes(kept, &there);
        there.clone()
    }

    fn writes(&self, kept: &Kept, before: &There) -> There {
        let next = self.folder.write(NEXT, kept.write().as_bytes());
        // Until then the file itself is as it was, whatever became of the next.
        let is_next = next.is_ok();
        let put = next.and_then(|()| self.folder.rename(NEXT, FILE));
        let mut there = if put.is_ok() {
            There::is(kept.clone())
        } else {
            self.finds().unwrap_or_else(|| {
                // Where nothing can be read either, it is the one or the other.
                let may_be = is_next.then(|| kept.clone());
                may_be.into_iter().fold(before.clone(), There::or)
            })
        };
        if there.all(|it| it == kept) {
            // What is set aside counts no more, where it is not that which is there. One
            // that stays is taken away with the next.
            if matches!(self.folder.read(FILE), Ok(Some(_))) {
                let _ = self.folder.remove(ASIDE);
            }
        } else if there.any(|it| it.is_called_off_by(kept)) {
            let _ = self.folder.rename(FILE, ASIDE);
            let aside = |there: There| {
                let each: Vec<_> = there.each().map(|it| it.clone().aside()).collect();
                each.into_iter().fold(there, There::or)
            };
            there = self.finds().unwrap_or_else(|| aside(there));
        }
        there
    }

    /// What the next start finds, by the folder's own word.
    fn finds(&self) -> Option<There> {
        let found = found(&self.folder).ok()?;
        Some(There::is(found.unwrap_or_default()))
    }
}

/// What the folder has, whichever of its names it is under.
fn found(folder: &impl Folder) -> io::Result<Result<Kept, Unread>> {
    let read = |name| {
        let bytes = folder.read(name)?;
        Ok::<_, io::Error>(bytes.map(|bytes| Kept::read(&bytes)))
    };
    if let Some(kept) = read(FILE)? {
        return Ok(kept);
    }
    let aside = read(ASIDE)?;
    Ok(aside.map_or_else(|| Ok(Kept::default()), |it| it.map(Kept::aside)))
}

#[cfg(test)]
mod tests {
    use prima::json;

    use super::*;
    use crate::kept::Owed;
    use crate::links::AttemptId;
    use crate::signin::{Account, Attempt};
    use crate::testkit::{Fails, FakeDraw, FakeFolder};

    /// A record of each kind that the next start takes otherwise.
    fn records() -> Vec<Kept> {
        let digit = "7".repeat(64);
        let account = format!(
            r#"{{"identifier": "per_{digit}", "handle": "alice", "seq": 1, "head": "sha256:{digit}", "key": "sha256:{digit}", "signed_in": true}}"#
        );
        let account = Account::read(&json::read(account.as_bytes()).unwrap()).unwrap();
        let of = |signed_in: bool, owed: Option<Owed>| {
            let mut kept = Kept::default();
            kept.account = Some(Account {
                signed_in,
                ..account.clone()
            });
            kept.owed = owed;
            kept
        };
        let draw = FakeDraw::default();
        let opens = || {
            let id = AttemptId::draw(&draw);
            let mut kept = of(false, None);
            kept.pending = Some(Attempt { id, expires_at: 9 });
            kept
        };
        let mut hushed = of(true, None);
        hushed.hushed = true;
        vec![
            Kept::default(),
            of(true, None),
            hushed,
            of(false, None),
            of(true, Some(Owed::SignOut)),
            of(true, Some(Owed::Removal)),
            opens(),
            opens(),
        ]
    }

    /// What is answered is what the next start finds, whichever step fails, and whether
    /// or not it was done all the same. Where nothing can be read it is among what may be,
    /// also once that was tried again.
    #[test]
    fn what_a_write_came_to_is_what_is_there() {
        let whole = [Fails::FULL, Fails::STUCK];
        let steps = (0..=2 * Fails::STEPS).flat_map(|after| {
            [(false, false), (false, true), (true, false), (true, true)].map(
                |(is_done, is_blind)| Fails {
                    after,
                    is_done,
                    is_blind,
                    ..Fails::STUCK
                },
            )
        });
        let fails: Vec<_> = whole.into_iter().chain(steps).collect();
        let records = records();
        for (nth, (before, next)) in records
            .iter()
            .flat_map(|it| records.iter().map(move |next| (it, next)))
            .enumerate()
        {
            for (then, fails, reads) in records
                .iter()
                .flat_map(|it| fails.iter().map(move |f| (it, *f)))
                .flat_map(|(then, fails)| [(then, fails, false), (then, fails, true)])
            {
                let folder = FakeFolder::of(before);
                let (store, read) = Store::open(folder.clone());
                assert_eq!(read.as_ref(), Ok(before));
                folder.fails(Some(fails));
                let mut all = vec![before];
                for kept in [next, then] {
                    all.push(kept);
                    if reads {
                        let _ = store.reads();
                    }
                    let (there, is) = (store.keep(kept), folder.finds());
                    assert!(there.any(|it| *it == is), "{nth} {fails:?}");
                    if !fails.is_blind {
                        assert_eq!(there, There::is(is.clone()), "{nth} {fails:?}");
                    }
                    // Nothing is there that was not, whole or set aside.
                    let is_known = |it: &&Kept| is == **it || is == (*it).clone().aside();
                    assert!(all.iter().any(is_known), "{nth} {fails:?}: {is:?}");
                    // To set something aside needs no room.
                    assert!(!fails.is_full || !is.is_called_off_by(kept), "{nth}");
                }
                folder.fails(None);
                assert_eq!(store.keep(then), There::is(then.clone()));
                assert_eq!(folder.names(), [FILE]);
                assert_eq!(Store::open(folder).1.as_ref(), Ok(then));
            }
        }
    }
}
