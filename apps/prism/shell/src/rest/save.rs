// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A file of the person's saved in the system's own window. The application
//! is told that it was, and never where.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use prism_host::bridge::Reply;
use prism_host::prima::GateRejection;
use prism_host::realm::Asker;
use tauri::Manager as _;
use tauri_plugin_dialog::FilePath;

use super::{dialog, undone};
use crate::Shell;

/// Where the person said that the one file being saved goes, and the folder
/// they saved in last, while this program runs: the system's window begins
/// there the next time, and not at the folder it begins at by itself.
#[derive(Default)]
pub(super) struct Said {
    place: Mutex<Option<(Asker, Place)>>,
    last: Mutex<Option<PathBuf>>,
}

impl Said {
    fn keep(&self, asker: Asker, place: Place) {
        *self.place.lock().unwrap_or_else(PoisonError::into_inner) = Some((asker, place));
    }

    fn take(&self, asker: Asker) -> Option<Place> {
        let mut said = self.place.lock().unwrap_or_else(PoisonError::into_inner);
        said.take_if(|(of, _)| *of == asker).map(|(_, place)| place)
    }

    /// A file was saved at `path`: the next is offered beside it.
    fn saved_at(&self, path: &Path) {
        let folder = path.parent().map(Path::to_path_buf);
        *self.last.lock().unwrap_or_else(PoisonError::into_inner) = folder;
    }

    /// The folder of the last file that was saved, where it is still one.
    fn last(&self) -> Option<PathBuf> {
        let last = self.last.lock().unwrap_or_else(PoisonError::into_inner);
        last.clone().filter(|folder| folder.is_dir())
    }
}

/// Has the person say where a file of this name goes. Before it takes the
/// place of another, the system's window asks them.
pub(crate) fn ask(shell: &Shell, asker: Asker, name: String) {
    let last = shell.app().state::<Said>().last();
    dialog::choose(
        shell,
        asker,
        move |files, then| {
            let files = files.set_file_name(name);
            let files = match last {
                Some(folder) => files.set_directory(folder),
                None => files,
            };
            files.save_file(then);
        },
        move |shell, chosen: Option<FilePath>| {
            let Some(chosen) = chosen else {
                shell.with(|homes, _| homes.replied(asker, Ok(Reply::Cancelled)));
                return;
            };
            let Ok(path) = chosen.into_path() else {
                shell.with(|homes, _| homes.replied(asker, Err(unsaved())));
                return;
            };
            shell.app().state::<Said>().keep(asker, Place::now(path));
            shell.with(|homes, now| homes.placed(asker, now));
        },
    );
}

/// All of it is here.
pub(crate) fn write(shell: &Shell, asker: Asker, bytes: Vec<u8>) {
    let place = shell.app().state::<Said>().take(asker);
    let app = shell.app().clone();
    shell.answer(asker, move || {
        let place = place.filter(|place| place.write(&bytes).is_ok());
        let place = place.ok_or_else(unsaved)?;
        app.state::<Said>().saved_at(&place.path);
        Ok(Reply::Saved)
    });
}

fn unsaved() -> GateRejection {
    undone("not_saved", "Couldn’t save the file there.")
}

struct Place {
    path: PathBuf,
    /// Whether a file was there as the person said so, which they were then
    /// asked about.
    replaces: bool,
}

impl Place {
    fn now(path: PathBuf) -> Self {
        let replaces = path.exists();
        Self { path, replaces }
    }

    /// Writes all of `bytes` there, or leaves what is there as it is. A file
    /// that came there since the person was asked is not theirs to lose.
    fn write(&self, bytes: &[u8]) -> io::Result<()> {
        // Of a link, what it leads to is replaced, and it stays one.
        let path = if self.replaces {
            fs::canonicalize(&self.path)?
        } else {
            self.path.clone()
        };
        if self.replaces && !path.is_file() {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        let folder = path.parent().ok_or(io::ErrorKind::InvalidInput)?;
        let part = Part::write(folder, bytes)?;
        if self.replaces {
            fs::rename(&part.0, &path)
        } else {
            prism_platform::publish(&part.0, &path)
        }
    }
}

/// All of a file beside where it goes, and so on the same disk. It is gone
/// again unless it takes its place.
struct Part(PathBuf);

impl Part {
    fn write(folder: &Path, bytes: &[u8]) -> io::Result<Self> {
        let (part, mut file) = Self::new(folder)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        // A disk that keeps no such mark saves the file all the same, as a
        // browser does.
        #[cfg(not(target_os = "linux"))]
        let _ = prism_platform::came_from_elsewhere(&part.0);
        Ok(part)
    }

    fn new(folder: &Path) -> io::Result<(Self, File)> {
        const TRIES: u32 = 100;
        let mut opens = OpenOptions::new();
        opens.write(true).create_new(true);
        for nth in 0..TRIES {
            let name = format!(".cyfr-{}-{nth}.part", std::process::id());
            let part = folder.join(name);
            match opens.open(&part) {
                Ok(file) => return Ok((Self(part), file)),
                Err(why) if why.kind() == io::ErrorKind::AlreadyExists => {}
                Err(why) => return Err(why),
            }
        }
        Err(io::ErrorKind::AlreadyExists.into())
    }
}

impl Drop for Part {
    fn drop(&mut self) {
        // One that took its place is there no more under this name.
        let _ = fs::remove_file(&self.0);
    }
}

#[cfg(test)]
mod tests {
    use super::super::testing::Folder;
    use super::*;

    fn names(folder: &Folder) -> Vec<String> {
        let entries = fs::read_dir(&folder.0).unwrap();
        let mut names: Vec<String> = entries
            .map(|entry| entry.unwrap().file_name().into_string().unwrap())
            .collect();
        names.sort();
        names
    }

    #[test]
    fn a_file_is_there_whole_and_nothing_beside_it() {
        let folder = Folder::new("saved");
        let path = folder.0.join("a.md");
        Place::now(path.clone()).write(b"one").unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"one");
        // Their person was asked before it takes the place of the first.
        Place::now(path.clone()).write(b"").unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"");
        assert_eq!(names(&folder), ["a.md"]);
    }

    #[test]
    fn what_came_there_since_is_not_written_over() {
        let folder = Folder::new("since");
        let path = folder.0.join("a.md");
        let place = Place::now(path.clone());
        fs::write(&path, b"another's").unwrap();
        assert!(place.write(b"one").is_err());
        assert_eq!(fs::read(&path).unwrap(), b"another's");
        assert_eq!(names(&folder), ["a.md"]);
    }

    #[test]
    fn what_cannot_be_written_leaves_nothing() {
        let folder = Folder::new("nowhere");
        assert!(Place::now(folder.0.join("no/a.md")).write(b"one").is_err());
        assert!(Place::now(folder.0.clone()).write(b"one").is_err());
        assert_eq!(names(&folder), Vec::<String>::new());
    }

    #[cfg(unix)]
    #[test]
    fn what_a_link_leads_to_is_replaced_and_the_link_stays() {
        let folder = Folder::new("link");
        let (real, link) = (folder.0.join("real"), folder.0.join("link"));
        fs::write(&real, b"old").unwrap();
        std::os::unix::fs::symlink(&real, &link).unwrap();
        Place::now(link.clone()).write(b"new").unwrap();
        assert_eq!(fs::read(&real).unwrap(), b"new");
        assert!(fs::symlink_metadata(&link).unwrap().is_symlink());
    }

    #[test]
    fn a_place_is_of_whoever_was_asked() {
        let asker = |id| Asker::App {
            generation: 1,
            load: 0,
            id,
        };
        let said = Said::default();
        said.keep(asker(1), Place::now(PathBuf::from("a")));
        assert!(said.take(asker(2)).is_none());
        assert!(said.take(asker(1)).is_some());
        assert!(said.take(asker(1)).is_none());
    }

    #[test]
    fn the_next_file_is_offered_where_the_last_was_saved_while_that_folder_is_there() {
        let folder = Folder::new("last");
        let said = Said::default();
        assert_eq!(said.last(), None);
        said.saved_at(&folder.0.join("a.md"));
        assert_eq!(said.last(), Some(folder.0.clone()));
        // A folder that is gone is none to begin in.
        said.saved_at(&folder.0.join("gone/a.md"));
        assert_eq!(said.last(), None);
    }
}
