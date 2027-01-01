// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an installer that was stopped on Windows had laid beside the app.
//!
//! It lays all of a CYFR in a folder of its own and the file `release` last,
//! which says which one lies there whole. Then it puts this program in its place
//! in one step, and the rest after it (`package/windows/place.nsh`, whose names
//! these are). So where this program is of that very release, what is there still
//! belongs beside it. Of any other, nothing is taken.

use std::ffi::OsStr;
use std::fs;
use std::io::{ErrorKind, Result};
use std::path::{Path, PathBuf};

const LAID: &str = "cyfr-next";
const MOST_LAID: u8 = 9;
const WHOLE: &str = "release";
/// What goes with the program.
const WITH_IT: [&str; 3] = ["cyfr-dial.exe", "licences.txt", "uninstall.exe"];

/// Puts in its place what the installer of `release`, which this program is of,
/// did not come to, and clears all else that one had laid. It is called as the
/// program starts, before it uses any of that. For what belongs in its place it
/// waits: for whoever reads one of the files, as a virus scanner does, and for an
/// installer at work. What cannot be cleared goes at a later start.
#[cfg(windows)]
pub fn finishes(release: &str) {
    use std::time::{Duration, Instant};

    let Ok(own) = std::env::current_exe() else {
        return;
    };
    let (Some(folder), Some(program)) = (own.parent(), own.file_name()) else {
        return;
    };
    if laid(folder).next().is_none() {
        return;
    }
    let within = Duration::from_secs(if is_due(folder, release) { 10 } else { 0 });
    let until = Instant::now() + within;
    let Some(_alone) = crate::system::alone(within) else {
        return;
    };
    while let Err(why) = finish(folder, program, release) {
        if Instant::now() > until {
            eprintln!("what an installer had laid is not in its place yet: {why}");
            return;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn laid(folder: &Path) -> impl Iterator<Item = PathBuf> {
    let each = (1..=MOST_LAID).map(move |nth| folder.join(format!("{LAID}-{nth}")));
    each.filter(|next| next.is_dir())
}

/// Which release lies there whole, or none where its installer was stopped before.
fn whole(next: &Path) -> Result<Option<String>> {
    match fs::read_to_string(next.join(WHOLE)) {
        Ok(of) => Ok(Some(of.trim_end().to_owned())),
        Err(why) if why.kind() == ErrorKind::NotFound => Ok(None),
        Err(why) => Err(why),
    }
}

/// Whether anything that lies there belongs in its place, or may, where nobody can
/// say yet which release it is.
fn is_due(folder: &Path, release: &str) -> bool {
    laid(folder).any(|next| {
        whole(&next).map_or(true, |of| of.as_deref() == Some(release))
            && WITH_IT.iter().any(|it| next.join(it).exists())
    })
}

/// Does it once, and fails only where something could not be put in its place. That
/// is left whole for the next time.
fn finish(folder: &Path, program: &OsStr, release: &str) -> Result<()> {
    let mut done = Ok(());
    for next in laid(folder) {
        let took = whole(&next).and_then(|of| {
            if of.as_deref() != Some(release) {
                return Ok(());
            }
            WITH_IT
                .iter()
                .try_for_each(|it| gone(fs::rename(next.join(it), folder.join(it))))
        });
        match took {
            Ok(()) => clears(&next, program),
            Err(why) => done = Err(why),
        }
    }
    done
}

/// Takes away what was laid there and nothing else, what says that it is whole
/// first. Somebody's own file there stays, and so does the folder then.
fn clears(next: &Path, program: &OsStr) {
    let laid = [WHOLE].into_iter().chain(WITH_IT).map(OsStr::new);
    for it in laid.chain([program]) {
        let _ = fs::remove_file(next.join(it));
    }
    let _ = fs::remove_dir(next);
}

/// What is not there any more needs nothing done.
fn gone(did: Result<()>) -> Result<()> {
    did.or_else(|why| match why.kind() {
        ErrorKind::NotFound => Ok(()),
        _ => Err(why),
    })
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;
    use std::sync::atomic::{AtomicU32, Ordering};

    use super::*;

    const PROGRAM: &str = "prism.exe";

    struct Folder(PathBuf);

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    /// A folder with the app of `own`, and what was laid beside it: of which
    /// release it says it is, where it is whole, and whose each file is.
    fn folder(own: &str, next: &[(&str, &[(&str, &str)])]) -> Folder {
        static MADE: AtomicU32 = AtomicU32::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("cyfr-laid-{}-{nth}", std::process::id());
        let folder = Folder(std::env::temp_dir().join(name));
        fs::create_dir(&folder.0).unwrap();
        for it in WITH_IT.iter().chain([&PROGRAM]) {
            fs::write(folder.0.join(it), own).unwrap();
        }
        for (nth, (release, files)) in next.iter().enumerate() {
            let next = folder.0.join(format!("{LAID}-{}", nth + 1));
            fs::create_dir(&next).unwrap();
            for (it, of) in *files {
                fs::write(next.join(it), of).unwrap();
            }
            if !release.is_empty() {
                fs::write(next.join(WHOLE), format!("{release}\r\n")).unwrap();
            }
        }
        folder
    }

    /// Whose each file is, in the order of `WITH_IT`, and what else is there.
    fn there(folder: &Path) -> (Vec<String>, Vec<String>) {
        let of = |it: &&str| fs::read_to_string(folder.join(it)).unwrap();
        let mut more: Vec<_> = fs::read_dir(folder)
            .unwrap()
            .map(|it| it.unwrap().file_name().into_string().unwrap())
            .filter(|it| it != PROGRAM && !WITH_IT.contains(&it.as_str()))
            .collect();
        more.sort();
        (WITH_IT.iter().map(of).collect(), more)
    }

    fn after(release: &str, folder: &Folder) -> (Vec<String>, Vec<String>) {
        finish(&folder.0, OsStr::new(PROGRAM), release).unwrap();
        there(&folder.0)
    }

    #[test]
    fn the_app_of_the_release_that_lies_there_takes_it() {
        let rest = [("licences.txt", "0.6.0"), ("uninstall.exe", "0.6.0")];
        let folder = folder("0.6.0", &[("0.6.0", &rest)]);
        fs::write(folder.0.join("licences.txt"), "0.5.0").unwrap();
        fs::write(folder.0.join("uninstall.exe"), "half").unwrap();
        assert_eq!(after("0.6.0", &folder), (vec!["0.6.0".into(); 3], vec![]));
    }

    #[test]
    fn no_other_app_takes_any_of_it() {
        let dial = ("cyfr-dial.exe", "0.6.0");
        // The program is there still, or went first as the installer gave up.
        for files in [&[dial, (PROGRAM, "0.6.0")][..], &[dial]] {
            // And one that begins as the other does.
            for (own, next) in [("0.5.0", "0.6.0"), ("0.6.0-rc.1", "0.6.0-rc.12")] {
                let folder = folder(own, &[(next, files)]);
                assert_eq!(after(own, &folder), (vec![own.into(); 3], vec![]));
            }
        }
    }

    #[test]
    fn what_was_not_whole_yet_is_nobodys() {
        let half = [("cyfr-dial.exe", "half"), ("licences.txt", "0.6.0")];
        let folder = folder("0.6.0", &[("", &half)]);
        assert_eq!(after("0.6.0", &folder), (vec!["0.6.0".into(); 3], vec![]));
    }

    #[test]
    fn of_two_it_takes_its_own() {
        let of = |release| [("cyfr-dial.exe", release)];
        let folder = folder("0.6.0", &[("0.7.0", &of("0.7.0")), ("0.6.0", &of("new"))]);
        let (is, more) = after("0.6.0", &folder);
        assert_eq!((is[0].as_str(), more), ("new", vec![]));
    }

    #[test]
    fn somebody_elses_file_stays() {
        let theirs = [("cyfr-dial.exe", "0.6.0"), ("letter.txt", "theirs")];
        let folder = folder("0.6.0", &[("0.6.0", &theirs)]);
        fs::create_dir(folder.0.join("next")).unwrap();
        let (_, more) = after("0.6.0", &folder);
        assert_eq!(more, ["cyfr-next-1", "next"]);
        let letter = folder.0.join("cyfr-next-1/letter.txt");
        assert_eq!(fs::read_to_string(letter).unwrap(), "theirs");
    }

    #[test]
    fn only_what_belongs_in_its_place_is_worth_waiting_for() {
        // A folder by a file's name can neither be removed nor replaced as one.
        let stuck = |at: PathBuf| {
            let _ = fs::remove_file(&at);
            fs::create_dir(&at).unwrap();
            fs::write(at.join("open"), "").unwrap();
        };
        let finish = |folder: &Folder| finish(&folder.0, OsStr::new(PROGRAM), "0.6.0");
        let dial = [("cyfr-dial.exe", "0.6.0"), ("licences.txt", "0.6.0")];

        let others = folder("0.6.0", &[("0.7.0", &dial), ("", &dial)]);
        stuck(others.0.join("cyfr-next-1/cyfr-dial.exe"));
        assert!(!is_due(&others.0, "0.6.0"));
        finish(&others).unwrap();
        assert!(!others.0.join("cyfr-next-1/licences.txt").exists());
        assert!(!others.0.join("cyfr-next-2").exists());

        let own = folder("0.6.0", &[("0.6.0", &dial)]);
        stuck(own.0.join("cyfr-dial.exe"));
        assert!(is_due(&own.0, "0.6.0"));
        finish(&own).unwrap_err();
        // It is all there for the next time.
        fs::remove_dir_all(own.0.join("cyfr-dial.exe")).unwrap();
        assert!(is_due(&own.0, "0.6.0"));
        finish(&own).unwrap();
        assert_eq!(there(&own.0), (vec!["0.6.0".into(); 3], vec![]));
    }

    #[test]
    fn the_installer_has_the_same_names() {
        let installer = include_str!("../../package/windows/place.nsh");
        let has = |line: &str| assert!(installer.lines().any(|it| it == line), "{line}");
        has(&format!("!define LAID \"$INSTDIR\\{LAID}\""));
        has(&format!("!define MOST_LAID {MOST_LAID}"));
        has(&format!("  Delete \"${{laid}}\\{WHOLE}\""));
        let of = |begins| {
            let lines = installer.lines().filter_map(move |it: &str| {
                let it = it.trim_start().strip_prefix(begins)?;
                Some(it.trim_end_matches('"').to_owned())
            });
            lines.collect::<BTreeSet<_>>()
        };
        let mut takes: BTreeSet<_> = WITH_IT.map(str::to_owned).into();
        takes.insert("${MAINBINARYNAME}.exe".into());
        assert_eq!(of("!insertmacro Takes \""), takes);
        takes.insert(WHOLE.into());
        assert_eq!(of("Delete \"${laid}\\"), takes);
    }
}
