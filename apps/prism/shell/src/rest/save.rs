// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A file of the person's saved in the system's own window. The application
//! is told that it was, and never where.

use std::collections::HashMap;
#[cfg(unix)]
use std::fs::Permissions;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write as _};
#[cfg(unix)]
use std::os::unix::fs::{MetadataExt as _, OpenOptionsExt as _, PermissionsExt as _, fchown};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use prism_host::bridge::Reply;
use prism_host::prima::GateRejection;
use prism_host::prima::identity::Identifier;
use prism_host::realm::Asker;
use tauri::Manager as _;
use tauri_plugin_dialog::FilePath;

use super::{dialog, undone};
use crate::Shell;

/// Where the person said that the one file being saved goes, and the folder
/// they saved in last, while this program runs: the system's window begins
/// there the next time, and not at the folder it begins at by itself. Each
/// account has its own: whoever signs in after another begins as anybody
/// does, and a file of the first that is written only then changes nothing
/// of theirs.
#[derive(Default)]
pub(super) struct Said {
    place: Mutex<Option<(Asker, Place)>>,
    last: Mutex<HashMap<Identifier, PathBuf>>,
}

impl Said {
    fn keep(&self, asker: Asker, place: Place) {
        *self.place.lock().unwrap_or_else(PoisonError::into_inner) = Some((asker, place));
    }

    fn take(&self, asker: Asker) -> Option<Place> {
        let mut said = self.place.lock().unwrap_or_else(PoisonError::into_inner);
        said.take_if(|(of, _)| *of == asker).map(|(_, place)| place)
    }

    /// A file of `whose` was saved at `path`: their next is offered beside it.
    fn saved_at(&self, whose: Identifier, path: &Path) {
        let mut last = self.last.lock().unwrap_or_else(PoisonError::into_inner);
        match path.parent() {
            Some(folder) => last.insert(whose, folder.to_path_buf()),
            None => last.remove(&whose),
        };
    }

    /// The folder of the last file that `whose` saved, where it is still one.
    fn last(&self, whose: Identifier) -> Option<PathBuf> {
        let last = self.last.lock().unwrap_or_else(PoisonError::into_inner);
        last.get(&whose).filter(|folder| folder.is_dir()).cloned()
    }
}

/// Who is signed in as something is asked of the shell.
fn whose(shell: &Shell) -> Option<Identifier> {
    let mut whose = None;
    shell.with(|homes, _| {
        whose = homes.whose();
        Vec::new()
    });
    whose
}

/// Has the person say where a file of this name goes. Before it takes the
/// place of another, the system's window asks them.
pub(crate) fn ask(shell: &Shell, asker: Asker, name: String) {
    let whose = whose(shell);
    let last = whose.and_then(|whose| shell.app().state::<Said>().last(whose));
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
            let place = Place::now(path, whose);
            shell.app().state::<Said>().keep(asker, place);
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
        // It is theirs who said where it goes, whoever is signed in by now.
        if let Some(whose) = place.whose {
            app.state::<Said>().saved_at(whose, &place.path);
        }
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
    /// Who said so, where somebody was signed in.
    whose: Option<Identifier>,
}

impl Place {
    fn now(path: PathBuf, whose: Option<Identifier>) -> Self {
        let replaces = path.exists();
        Self {
            path,
            replaces,
            whose,
        }
    }

    /// Writes all of `bytes` there, or leaves what is there as it is. A file
    /// that came there since the person was asked is not theirs to lose, and
    /// one that is replaced stays as closed to others as it was.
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
        let part = Part::write(folder, bytes, self.replaces.then_some(&*path))?;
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
    fn write(folder: &Path, bytes: &[u8], replaced: Option<&Path>) -> io::Result<Self> {
        let (part, mut file) = Self::new(folder, replaced.is_some())?;
        // While it may be written: a Mac marks no file that only reads.
        #[cfg(target_os = "macos")]
        prism_platform::came_from_elsewhere(&part.0)?;
        #[cfg(unix)]
        if let Some(replaced) = replaced {
            part.opens_as(&file, replaced)?;
        }
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        // A disk that keeps no such mark saves the file all the same, as a
        // browser does.
        #[cfg(windows)]
        let _ = prism_platform::came_from_elsewhere(&part.0);
        Ok(part)
    }

    /// One that is to replace a file is its person's alone at first, before
    /// anything is in it.
    fn new(folder: &Path, replaces: bool) -> io::Result<(Self, File)> {
        const TRIES: u32 = 100;
        let mut opens = OpenOptions::new();
        opens.write(true).create_new(true);
        #[cfg(unix)]
        if replaces {
            opens.mode(0o600);
        }
        #[cfg(not(unix))]
        let _ = replaces;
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

    /// Has this, which is `file`, open to whoever the one at `replaced` is open to,
    /// and to nobody else. Where it can't be of the same group, its own group and
    /// everyone else may only do what both might. Where its disk keeps nothing of
    /// that, or not the access list there is, it stays its person's alone. A Mac goes
    /// by the list of its folder even then, so nothing is saved there.
    #[cfg(unix)]
    fn opens_as(&self, file: &File, replaced: &Path) -> io::Result<()> {
        let was = fs::metadata(replaced)?;
        let is_of_it = file.metadata()?.gid() == was.gid();
        let mode = if is_of_it || fchown(file, None, Some(was.gid())).is_ok() {
            was.mode() & 0o777
        } else {
            in_another_group(was.mode())
        };
        // The list first: whom it shuts out never finds the file open.
        let mode = match prism_platform::keeps_list(replaced, &self.0) {
            Ok(()) => mode,
            Err(why) if cfg!(target_os = "macos") => return Err(why),
            Err(_) => was.mode() & 0o700,
        };
        let _ = file.set_permissions(Permissions::from_mode(mode));
        Ok(())
    }
}

/// What a file of `mode` is open to where its group is another: that one and
/// everyone else may only do what both might.
#[cfg(unix)]
const fn in_another_group(mode: u32) -> u32 {
    let both = mode >> 3 & mode & 7;
    mode & 0o700 | both << 3 | both
}

impl Drop for Part {
    fn drop(&mut self) {
        // One that took its place is there no more under this name. What the other
        // was not to be deleted by holds for this one until it is taken off.
        #[cfg(target_os = "macos")]
        let _ = prism_platform::drops_list(&self.0);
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
        Place::now(path.clone(), None).write(b"one").unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"one");
        // Their person was asked before it takes the place of the first.
        Place::now(path.clone(), None).write(b"").unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"");
        assert_eq!(names(&folder), ["a.md"]);
    }

    #[test]
    fn what_came_there_since_is_not_written_over() {
        let folder = Folder::new("since");
        let path = folder.0.join("a.md");
        let place = Place::now(path.clone(), None);
        fs::write(&path, b"another's").unwrap();
        assert!(place.write(b"one").is_err());
        assert_eq!(fs::read(&path).unwrap(), b"another's");
        assert_eq!(names(&folder), ["a.md"]);
    }

    #[test]
    fn what_cannot_be_written_leaves_nothing() {
        let folder = Folder::new("nowhere");
        assert!(
            Place::now(folder.0.join("no/a.md"), None)
                .write(b"one")
                .is_err()
        );
        assert!(Place::now(folder.0.clone(), None).write(b"one").is_err());
        assert_eq!(names(&folder), Vec::<String>::new());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn what_is_not_to_be_deleted_stays_and_nothing_beside_it() {
        let folder = Folder::new("not-deleted");
        let path = folder.0.join("a.txt");
        fs::write(&path, b"old").unwrap();
        let chmod = |args: &[&str]| {
            let mut chmod = std::process::Command::new("/bin/chmod");
            assert!(chmod.args(args).arg(&path).status().unwrap().success());
        };
        chmod(&["+a", "everyone deny delete"]);
        let written = Place::now(path.clone(), None).write(b"new");
        chmod(&["-N"]);
        assert!(written.is_err());
        assert_eq!(fs::read(&path).unwrap(), b"old");
        assert_eq!(names(&folder), ["a.txt"]);
    }

    #[cfg(unix)]
    #[test]
    fn what_a_link_leads_to_is_replaced_and_the_link_stays() {
        let folder = Folder::new("link");
        let (real, link) = (folder.0.join("real"), folder.0.join("link"));
        fs::write(&real, b"old").unwrap();
        std::os::unix::fs::symlink(&real, &link).unwrap();
        Place::now(link.clone(), None).write(b"new").unwrap();
        assert_eq!(fs::read(&real).unwrap(), b"new");
        assert!(fs::symlink_metadata(&link).unwrap().is_symlink());
    }

    /// How far the file at `path` is open to others.
    #[cfg(unix)]
    fn mode(path: &Path) -> u32 {
        fs::metadata(path).unwrap().mode() & 0o7777
    }

    #[cfg(unix)]
    #[test]
    fn a_file_that_is_replaced_stays_as_closed_as_it_was() {
        let folder = Folder::new("closed");
        let (path, link) = (folder.0.join("a.md"), folder.0.join("link"));
        std::os::unix::fs::symlink(&path, &link).unwrap();
        for (was, stays) in [
            (0o600, 0o600),
            (0o640, 0o640),
            (0o604, 0o604),
            (0o666, 0o666),
            (0o4755, 0o755),
            (0o444, 0o444),
        ] {
            for at in [&path, &link] {
                let _ = fs::remove_file(&path);
                fs::write(&path, b"old").unwrap();
                fs::set_permissions(&path, Permissions::from_mode(was)).unwrap();
                Place::now(at.clone(), None).write(b"new").unwrap();
                assert_eq!(fs::read(&path).unwrap(), b"new");
                assert_eq!(mode(&path), stays, "{was:o}");
                #[cfg(target_os = "macos")]
                {
                    let mut marks = std::process::Command::new("/usr/bin/xattr");
                    let marks = marks.args(["-p", "com.apple.quarantine"]).arg(&path);
                    assert!(marks.status().unwrap().success(), "{was:o}");
                }
            }
        }
        for (was, stays) in [
            (0o644, 0o644),
            (0o640, 0o600),
            (0o604, 0o600),
            (0o664, 0o644),
        ] {
            assert_eq!(in_another_group(0o100_000 | was), stays, "{was:o}");
        }
        // It is nobody else's from the moment it is there.
        let (part, _file) = Part::new(&folder.0, true).unwrap();
        assert_eq!(mode(&part.0), 0o600);
    }

    #[test]
    fn a_place_is_of_whoever_was_asked() {
        let asker = |id| Asker::App {
            generation: 1,
            load: 0,
            id,
        };
        let said = Said::default();
        said.keep(asker(1), Place::now(PathBuf::from("a"), None));
        assert!(said.take(asker(2)).is_none());
        assert!(said.take(asker(1)).is_some());
        assert!(said.take(asker(1)).is_none());
    }

    #[test]
    fn the_next_file_is_offered_where_its_person_saved_last_and_to_nobody_else() {
        let (hers, his) = (Folder::new("hers"), Folder::new("his"));
        let account = |digit: &str| Identifier::parse(&format!("per_{}", digit.repeat(64)));
        let (ada, bob) = (account("a").unwrap(), account("b").unwrap());
        // Whichever of the two is written last, each has their own folder:
        // one of hers that ends after he has saved takes nothing of his.
        for hers_ends_last in [false, true] {
            let said = Said::default();
            assert_eq!((said.last(ada), said.last(bob)), (None, None));
            if hers_ends_last {
                said.saved_at(bob, &his.0.join("b.md"));
                said.saved_at(ada, &hers.0.join("a.md"));
            } else {
                said.saved_at(ada, &hers.0.join("a.md"));
                said.saved_at(bob, &his.0.join("b.md"));
            }
            assert_eq!(said.last(ada), Some(hers.0.clone()));
            assert_eq!(said.last(bob), Some(his.0.clone()));
        }
        // A folder that is gone is none to begin in.
        let said = Said::default();
        said.saved_at(ada, &hers.0.join("gone/a.md"));
        assert_eq!(said.last(ada), None);
    }
}
