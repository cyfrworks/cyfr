// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Files a person picks in the system's own window. The application is given
//! what is in them, and never where they are.

use std::fs::{self, File};
use std::io::{self, Read as _};
use std::path::{Path, PathBuf};

use prism_host::bridge::{MAX_PICKED_BYTES, MAX_PICKED_TOGETHER, Picked, Reply, is_within_a_pick};
use prism_host::prima::GateRejection;
use prism_host::realm::Asker;
use prism_host::refusals::Fault;
use tauri_plugin_dialog::FilePath;

use super::{dialog, undone};
use crate::Shell;

pub(crate) fn pick(shell: &Shell, asker: Asker, accept: &[String], many: bool) {
    let endings = endings(accept);
    dialog::choose(
        shell,
        asker,
        move |mut files, then: Box<dyn FnOnce(Vec<FilePath>) + Send>| {
            if let Some(endings) = endings {
                let endings: Vec<&str> = endings.iter().map(String::as_str).collect();
                files = files.add_filter("Files", &endings);
            }
            if many {
                files.pick_files(|picked| then(picked.unwrap_or_default()));
            } else {
                files.pick_file(|picked| then(picked.into_iter().collect()));
            }
        },
        move |shell, picked| {
            let came = if picked.is_empty() {
                Ok(Reply::Cancelled)
            } else {
                read(picked)
            };
            shell.with(|homes, _| homes.replied(asker, came));
        },
    );
}

/// The endings `accept` asks for, as `.png` is one. The system's window
/// knows a file by nothing else, so where a kind is named in another way it
/// shows them all.
fn endings(accept: &[String]) -> Option<Vec<String>> {
    let is_plain =
        |part: &str| !part.is_empty() && part.bytes().all(|it| it.is_ascii_alphanumeric());
    let ending = |it: &String| {
        let ending = it.strip_prefix('.')?;
        ending.split('.').all(is_plain).then(|| ending.to_owned())
    };
    let endings: Option<Vec<String>> = accept.iter().map(ending).collect();
    endings.filter(|it| !it.is_empty())
}

fn read(picked: Vec<FilePath>) -> Result<Reply, GateRejection> {
    let unread = || {
        undone(
            "not_read",
            "This computer could not read that file. Nothing was picked.",
        )
    };
    let paths: Result<Vec<PathBuf>, _> = picked.into_iter().map(FilePath::into_path).collect();
    let files = files(&paths.map_err(|_| unread())?).map_err(|_| unread())?;
    let files = files.ok_or_else(|| Fault::TooLarge.rejection())?;
    Ok(Reply::Picked(files))
}

/// What is in each of `paths`, or none where that is more than one pick
/// hands over: by what each is said to hold before one is opened, and by what
/// each held.
fn files(paths: &[PathBuf]) -> io::Result<Option<Vec<Picked>>> {
    let sizes: io::Result<Vec<usize>> = paths.iter().map(|path| size(path)).collect();
    if !is_within_a_pick(&sizes?) {
        return Ok(None);
    }
    let mut picked = Vec::with_capacity(paths.len());
    let mut left = MAX_PICKED_TOGETHER;
    for path in paths {
        // One byte more than there may be says that there is more.
        let most = left.min(MAX_PICKED_BYTES);
        let mut bytes = Vec::new();
        File::open(path)?
            .take(most as u64 + 1)
            .read_to_end(&mut bytes)?;
        if bytes.len() > most {
            return Ok(None);
        }
        left -= bytes.len();
        let name = path.file_name().unwrap_or_default();
        picked.push(Picked {
            name: name.to_string_lossy().into_owned(),
            media: String::new(),
            bytes,
        });
    }
    Ok(Some(picked))
}

/// How large the file at `path` is. What is no plain file may never end, and
/// is not opened.
fn size(path: &Path) -> io::Result<usize> {
    let is = fs::metadata(path)?;
    if !is.is_file() {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    Ok(usize::try_from(is.len()).unwrap_or(usize::MAX))
}

#[cfg(test)]
mod tests {
    use prism_host::bridge::MAX_PICKED;

    use super::*;

    /// A folder of its own for one test, gone with it.
    struct Folder(PathBuf);

    impl Folder {
        fn new(name: &str) -> Self {
            let folder = std::env::temp_dir().join(format!("cyfr-{name}-{}", std::process::id()));
            fs::create_dir_all(&folder).unwrap();
            Self(folder)
        }

        /// A file of `size` bytes, which takes no room on the disk.
        fn file(&self, name: &str, size: u64) -> PathBuf {
            let path = self.0.join(name);
            File::create(&path).unwrap().set_len(size).unwrap();
            path
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn what_is_picked_is_read_whole_and_its_place_is_told_to_nobody() {
        let folder = Folder::new("picked");
        let path = folder.0.join("Zoë's notes.txt");
        fs::write(&path, b"two\r\nlines\0").unwrap();
        let empty = folder.file("empty", 0);
        let picked = files(&[path, empty]).unwrap().unwrap();
        let read: Vec<(&str, &[u8])> = picked.iter().map(|it| (&*it.name, &*it.bytes)).collect();
        assert_eq!(
            read,
            [("Zoë's notes.txt", &b"two\r\nlines\0"[..]), ("empty", b"")]
        );
    }

    #[test]
    fn no_more_is_read_than_one_pick_hands_over() {
        let folder = Folder::new("bounds");
        let most = MAX_PICKED_BYTES as u64;
        let whole = folder.file("whole", most);
        let more = folder.file("more", most + 1);
        let read = |paths: &[&PathBuf]| {
            let paths: Vec<PathBuf> = paths.iter().map(|it| (*it).clone()).collect();
            files(&paths).unwrap().map(|picked| picked.len())
        };
        assert_eq!(read(&[&whole; 3]), Some(3));
        assert_eq!(read(&[&whole; 4]), None);
        assert_eq!(read(&[&more]), None);
        let one = folder.file("one", 1);
        assert_eq!(read(&[&one; MAX_PICKED]), Some(MAX_PICKED));
        assert_eq!(read(&[&one; MAX_PICKED + 1]), None);
    }

    /// Some files of the system's say that they are empty, and are not.
    #[cfg(target_os = "linux")]
    #[test]
    fn what_a_file_holds_counts_and_not_what_it_says() {
        let path = PathBuf::from("/proc/self/status");
        assert_eq!(size(&path).unwrap(), 0);
        let picked = files(&[path]).unwrap().unwrap();
        assert!(!picked[0].bytes.is_empty());
    }

    #[test]
    fn what_cannot_be_read_is_said_without_its_place() {
        let folder = Folder::new("unread");
        for path in [folder.0.clone(), folder.0.join("gone")] {
            let refused = read(vec![FilePath::Path(path)]).unwrap_err();
            assert_eq!(refused.refusal().reason.as_str(), "not_read");
            assert!(!format!("{refused:?}").contains("cyfr-unread"));
        }
    }

    #[test]
    fn a_kind_is_known_by_its_ending() {
        let of = |accept: &[&str]| {
            let accept: Vec<String> = accept.iter().map(|it| (*it).to_owned()).collect();
            endings(&accept)
        };
        let both = Some(vec!["png".to_owned(), "tar.gz".to_owned()]);
        assert_eq!(of(&[".png", ".tar.gz"]), both);
        assert_eq!(of(&[]), None);
        for other in ["image/*", ".", ".a;b", ".a\0b", ".*", "..", ".a.", ".a/b"] {
            assert_eq!(of(&[".png", other]), None, "{other:?}");
        }
    }
}
