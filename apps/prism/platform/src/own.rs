// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the app keeps on the computer is for its person alone, whatever the
//! folders above it let others do. On Windows a person's local data is theirs
//! already, by what the folder it is in hands down.

#[cfg(unix)]
use std::fs;
use std::fs::{DirBuilder, File, OpenOptions};
use std::io;
use std::path::Path;

/// Makes `folder` for its person alone, with those above it that are not
/// there. One that is there already is theirs alone from now on.
pub fn folder(folder: &Path) -> io::Result<()> {
    let mut made = DirBuilder::new();
    made.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut made, 0o700);
    made.create(folder)?;
    #[cfg(unix)]
    narrows(folder);
    Ok(())
}

/// Makes the file at `path`, which is not there yet, for its person alone.
pub fn file(path: &Path) -> io::Result<File> {
    let mut made = OpenOptions::new();
    made.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut made, 0o600);
    made.open(path)
}

/// Has all that is in `folder` be its person's alone, where it is there: a
/// program before this one may have made it for others too.
#[cfg(unix)]
pub fn all_in(folder: &Path) {
    if !folder.is_dir() {
        return;
    }
    narrows(folder);
    for entry in fs::read_dir(folder).into_iter().flatten().flatten() {
        // What a link leads to lies elsewhere, and is not the app's to change.
        match entry.file_type() {
            Ok(is) if is.is_dir() => all_in(&entry.path()),
            Ok(is) if is.is_file() => narrows(&entry.path()),
            Ok(_) | Err(_) => {}
        }
    }
}

#[cfg(not(unix))]
pub fn all_in(_: &Path) {}

/// Takes from everybody else what they may do with `path`. A disk that knows
/// no such thing keeps it as it is, and the app goes on.
#[cfg(unix)]
fn narrows(path: &Path) {
    use std::os::unix::fs::PermissionsExt as _;
    let narrowed = fs::metadata(path).and_then(|is| {
        let mode = is.permissions().mode();
        if mode & 0o077 == 0 {
            return Ok(());
        }
        fs::set_permissions(path, fs::Permissions::from_mode(mode & 0o700))
    });
    if let Err(why) = narrowed {
        eprintln!("others may read what this app keeps: {why}");
    }
}

#[cfg(all(test, unix))]
mod tests {
    use std::io::Write as _;
    use std::os::unix::fs::{PermissionsExt as _, symlink};
    use std::path::PathBuf;

    use super::*;

    struct Place(PathBuf);

    impl Place {
        fn new(name: &str) -> Self {
            let own = format!("prism-own-{}-{name}", std::process::id());
            let place = Self(std::env::temp_dir().join(own));
            fs::create_dir_all(&place.0).unwrap();
            place
        }

        fn at(&self, path: &str) -> PathBuf {
            self.0.join(path)
        }

        /// Has `path` be open to everybody.
        fn opens(&self, path: &str) {
            fs::set_permissions(self.at(path), fs::Permissions::from_mode(0o777)).unwrap();
        }

        fn mode(&self, path: &str) -> u32 {
            fs::metadata(self.at(path)).unwrap().permissions().mode() & 0o777
        }
    }

    impl Drop for Place {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn what_is_made_is_its_persons_alone() {
        let place = Place::new("made");
        folder(&place.at("share/app")).unwrap();
        file(&place.at("share/app/key"))
            .unwrap()
            .write_all(b"one")
            .unwrap();
        assert_eq!(place.mode("share"), 0o700);
        assert_eq!(place.mode("share/app"), 0o700);
        assert_eq!(place.mode("share/app/key"), 0o600);
        // One that is there is not opened: whoever made it may hold it still.
        assert!(file(&place.at("share/app/key")).is_err());
        // Made again it is closed to whom it was opened, with what is in it.
        place.opens("share/app");
        folder(&place.at("share/app")).unwrap();
        assert_eq!(place.mode("share/app"), 0o700);
        assert_eq!(fs::read(place.at("share/app/key")).unwrap(), b"one");
    }

    #[test]
    fn what_was_there_is_its_persons_alone_and_nothing_elsewhere_is_changed() {
        let place = Place::new("there");
        fs::create_dir_all(place.at("app/update")).unwrap();
        for path in ["app/device.pub", "app/update/package", "elsewhere"] {
            fs::write(place.at(path), "one").unwrap();
            place.opens(path);
        }
        for path in ["app", "app/update"] {
            place.opens(path);
        }
        symlink(place.at("elsewhere"), place.at("app/link")).unwrap();
        all_in(&place.at("app"));
        let modes = ["app", "app/update", "app/device.pub", "app/update/package"];
        assert_eq!(modes.map(|path| place.mode(path)), [0o700; 4]);
        assert_eq!(place.mode("elsewhere"), 0o777);
        // Where there is none, none is made.
        all_in(&place.at("none"));
        assert!(!place.at("none").exists());
    }
}
