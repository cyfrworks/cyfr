// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each system brings to `prism-host`: where the device's key is kept,
//! the device's lock, and the prompt that shows that its person is there. The
//! traits are the host's, and so is every rule: a system does what it is
//! asked, and answers what it saw.
//!
//! It is the one crate of the client with `unsafe` code. Each such call
//! stands by itself, and says why it is sound.

use std::io::{self, ErrorKind};
use std::path::Path;
use std::sync::Arc;

use prism_host::keys::{Holder, Presence};
use prism_host::links::Sessions;
use prism_host::lock::LockWatch;
use prism_host::outside::Clock;
use prism_host::passkeys::Passkeys;

#[cfg(any(windows, test))]
mod laid;
#[cfg(not(target_os = "linux"))]
mod later;
pub mod own;
#[cfg(any(target_os = "macos", windows, test))]
mod sealed;
#[cfg_attr(target_os = "linux", path = "linux/mod.rs")]
#[cfg_attr(target_os = "macos", path = "macos/mod.rs")]
#[cfg_attr(windows, path = "windows/mod.rs")]
mod system;

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
compile_error!("the device key has no store on this system");

#[cfg(windows)]
pub use laid::finishes;
#[cfg(not(target_os = "linux"))]
pub use later::later;
#[cfg(windows)]
pub use system::asks_no_more;
/// The system's own notices, and on a Mac the number at the icon. On Linux
/// both go over the bus that the window toolkit has.
#[cfg(not(target_os = "linux"))]
pub use system::notices;
#[cfg(not(target_os = "linux"))]
pub use system::presses;
#[cfg(target_os = "macos")]
pub use system::{
    InDock, comes_forward, exchange, exchanges, hears_of_the_dock, hides, hides_no_more, in_dock,
    quits, shows_over,
};
#[cfg(target_os = "linux")]
pub use system::{Shown, sees_keys, session_ends, shown, went_down};
#[cfg(windows)]
pub use system::{
    Still, changes_front, drawn, goes_from_front, hands_on_front, is_in_front, page_ends,
    page_hears, shows_put_away, still,
};
#[cfg(any(target_os = "macos", windows))]
pub use system::{hold, stands_alone};
pub use system::{is_another_in_front, refuse};

/// What the program is given of the device it runs on.
pub struct Platform {
    pub holder: Arc<dyn Holder>,
    pub watch: Arc<dyn LockWatch>,
    pub presence: Arc<dyn Presence>,
    /// None where a page is opened in the default browser, and its link
    /// starts the program.
    pub sessions: Option<Arc<dyn Sessions>>,
}

/// This device's own. What it keeps of a key is in `folder`, which is its
/// person's alone from here on, and `clock` is the host's: how long a person's
/// presence lasts is counted by it.
pub fn open(folder: &Path, clock: Arc<dyn Clock>) -> Platform {
    own::all_in(folder);
    system::open(folder, clock)
}

/// The system's own window for a passkey of `site`, where it gives this program
/// those. A Mac does to one that was signed for the site (`package/mac`), and
/// asks that in its time: where it then gives none, the browser opens.
pub fn passkeys(site: &str) -> Option<Arc<dyn Passkeys>> {
    #[cfg(target_os = "macos")]
    return system::passkeys(site);
    #[cfg(not(target_os = "macos"))]
    {
        let _ = site;
        None
    }
}

/// Whether the person's session at the computer is ending. A Mac and Windows
/// end a program for that, or tell it, by another way than its window's.
#[cfg(not(target_os = "linux"))]
pub fn session_ends() -> bool {
    false
}

/// Gives the file at `from` the name `to` on the same disk, where nothing has
/// it, in one step: it is there whole, or what is there stays. Some disks
/// have no such step, and there it is linked under its name instead, which
/// replaces nothing either. On one that has no links, its name is taken
/// first.
pub fn publish(from: &Path, to: &Path) -> io::Result<()> {
    match system::move_new(from, to) {
        Err(why) if why.kind() != ErrorKind::AlreadyExists => {}
        moved => return moved,
    }
    match std::fs::hard_link(from, to) {
        Ok(()) => {
            // It is there by now, whatever becomes of its first name.
            let _ = std::fs::remove_file(from);
            Ok(())
        }
        Err(why)
            if why
                .raw_os_error()
                .is_some_and(|it| system::NO_LINKS.contains(&it)) =>
        {
            take(from, to)
        }
        Err(why) => Err(why),
    }
}

/// Takes the name `to` with an empty file, which nothing does over another's,
/// and has the one at `from` replace that at once. Where it cannot, the empty
/// one goes again.
fn take(from: &Path, to: &Path) -> io::Result<()> {
    std::fs::File::create_new(to)?;
    std::fs::rename(from, to).inspect_err(|_| {
        let _ = std::fs::remove_file(to);
    })
}

#[cfg(windows)]
pub use system::{ends_with_this, front};

/// Has the process `number`, which this program started, end once this one is
/// gone. Here it does by itself: its input is a pipe from this program, and
/// ends with it.
#[cfg(not(windows))]
pub fn ends_with_this(_number: u32) -> io::Result<()> {
    Ok(())
}

/// Puts plain text on the clipboard. On Linux that is the window toolkit's,
/// which the program has.
#[cfg(not(target_os = "linux"))]
pub fn copy(text: &str) -> io::Result<()> {
    system::copy(text)
}

/// The same with text that is a secret: it stays on this computer, and out of what
/// the system and other programs keep of a clipboard, as far as they go by what each
/// system has for that. It is there so, or not at all.
#[cfg(not(target_os = "linux"))]
pub fn copy_secret(text: &str) -> io::Result<()> {
    system::copy_secret(text)
}

/// Gives the file at `to` the access list of the one at `from`, or none where
/// that has none, whatever its folder gives to every new file.
#[cfg(unix)]
pub fn keeps_list(from: &Path, to: &Path) -> io::Result<()> {
    system::keeps_list(from, to)
}

/// Takes the access list of the file at `path` from it, where it has one.
#[cfg(target_os = "macos")]
pub fn drops_list(path: &Path) -> io::Result<()> {
    system::drops_list(path)
}

/// Marks the file at `path` as one that came from elsewhere, so that the
/// system asks its person before it is run. Linux has no such mark.
#[cfg(not(target_os = "linux"))]
pub fn came_from_elsewhere(path: &Path) -> io::Result<()> {
    system::came_from_elsewhere(path)
}

#[cfg(all(test, not(target_os = "linux")))]
mod tests {
    /// Read back by the system's own program.
    #[test]
    fn what_came_from_elsewhere_says_so() {
        let path = std::env::temp_dir().join(format!("cyfr-mark-{}", std::process::id()));
        std::fs::write(&path, "one").unwrap();
        super::came_from_elsewhere(&path).unwrap();
        let mut reads = if cfg!(windows) {
            let mut reads = Command::new("powershell");
            reads.args([
                "-NoProfile",
                "-Command",
                "Get-Content -Stream Zone.Identifier -LiteralPath $env:MARKED",
            ]);
            reads
        } else {
            let mut reads = Command::new("/usr/bin/xattr");
            reads.args(["-p", "com.apple.quarantine"]).arg(&path);
            reads
        };
        let read = reads.env("MARKED", &path).output().unwrap().stdout;
        let bytes = std::fs::read(&path).unwrap();
        std::fs::remove_file(&path).unwrap();
        let read = String::from_utf8(read).unwrap();
        let mark = if cfg!(windows) { "ZoneId=3" } else { "0081;" };
        assert!(read.contains(mark), "{read:?}");
        assert_eq!(bytes, b"one");
    }

    use std::process::Command;

    /// What the system's own program reads of the clipboard, as the next one to paste
    /// does.
    fn pasted() -> String {
        let (program, args): (&str, &[&str]) = if cfg!(windows) {
            let script = "[Console]::OutputEncoding = [Text.Encoding]::UTF8; \
                          [Console]::Write((Get-Clipboard -Raw))";
            ("powershell", &["-NoProfile", "-Command", script])
        } else {
            ("/usr/bin/pbpaste", &[])
        };
        let mut paste = Command::new(program);
        paste.args(args).env("LC_ALL", "en_US.UTF-8");
        let pasted = paste.output().unwrap().stdout;
        String::from_utf8(pasted).unwrap().replace("\r\n", "\n")
    }

    /// What is there beside the text to say that it is a secret, each with its bytes, as
    /// another program reads it: on a Mac they have none.
    fn marks() -> Vec<String> {
        let (program, args): (&str, &[&str]) = if cfg!(windows) {
            let script = "Add-Type -AssemblyName System.Windows.Forms; \
                          $there = [Windows.Forms.Clipboard]::GetDataObject(); \
                          foreach ($name in $there.GetFormats($false) -match 'Clipboard') { \
                          \"$name $($there.GetData($name).ToArray())\" }";
            ("powershell", &["-NoProfile", "-Command", script])
        } else {
            let script = "ObjC.import('AppKit'); \
                          const there = $.NSPasteboard.generalPasteboard; \
                          const names = there.types.js.map((it) => it.js); \
                          names.filter((it) => it.startsWith('org.nspasteboard.')) \
                          .map((it) => `${it} ${there.dataForType(it).length}`).join('\\n')";
            ("/usr/bin/osascript", &["-l", "JavaScript", "-e", script])
        };
        let read = Command::new(program).args(args).output().unwrap();
        let said = String::from_utf8(read.stdout).unwrap();
        let mut marks: Vec<_> = said.lines().map(|it| it.trim().to_owned()).collect();
        marks.retain(|it| !it.is_empty());
        marks.sort();
        marks
    }

    #[test]
    #[ignore = "it takes the place of what is on this computer's clipboard"]
    fn what_is_copied_is_there_for_the_next_program_and_a_secret_says_that_it_is_one() {
        let kept_out: &[&str] = if cfg!(windows) {
            &[
                "CanIncludeInClipboardHistory 0 0 0 0",
                "CanUploadToCloudClipboard 0 0 0 0",
                "ExcludeClipboardContentFromMonitorProcessing 1 0 0 0",
            ]
        } else {
            &[
                "org.nspasteboard.ConcealedType 0",
                "org.nspasteboard.TransientType 0",
            ]
        };
        let long = "é".repeat(65_536);
        for text in ["one", "zwei \"Zeilen\"\nund 三 👩‍🚀 $HOME %PATH%\n", &long] {
            super::copy_secret(text).unwrap();
            assert_eq!(pasted(), text);
            assert_eq!(marks(), kept_out);
            // What comes after it is none.
            super::copy(text).unwrap();
            assert_eq!(pasted(), text);
            assert_eq!(marks(), Vec::<String>::new());
        }
    }
}

#[cfg(test)]
mod publishing {
    use std::fs;

    #[test]
    fn a_file_is_published_over_nothing() {
        let folder = std::env::temp_dir().join(format!("cyfr-publish-{}", std::process::id()));
        fs::create_dir_all(&folder).unwrap();
        let (from, to) = (folder.join("from"), folder.join("to é"));
        fs::write(&from, "one").unwrap();
        super::publish(&from, &to).unwrap();
        assert!(!from.exists());
        fs::write(&from, "two").unwrap();
        let refused = super::publish(&from, &to).unwrap_err();
        assert_eq!(refused.kind(), std::io::ErrorKind::AlreadyExists);
        assert_eq!(fs::read_to_string(&to).unwrap(), "one");
        assert_eq!(fs::read_to_string(&from).unwrap(), "two");
        // A Mac keeps files of its own beside these on some disks.
        let _ = fs::remove_dir_all(&folder);
    }

    /// As on a disk that has neither the one step nor links.
    #[test]
    fn a_name_that_is_taken_first_is_no_others_and_is_given_back() {
        let folder = std::env::temp_dir().join(format!("cyfr-take-{}", std::process::id()));
        fs::create_dir_all(&folder).unwrap();
        let (from, to) = (folder.join("from"), folder.join("to"));
        assert!(super::take(&from, &to).is_err());
        assert!(!to.exists(), "the empty one is gone again");
        fs::write(&from, "one").unwrap();
        super::take(&from, &to).unwrap();
        assert_eq!(fs::read_to_string(&to).unwrap(), "one");
        fs::write(&from, "two").unwrap();
        let refused = super::take(&from, &to).unwrap_err();
        assert_eq!(refused.kind(), std::io::ErrorKind::AlreadyExists);
        assert_eq!(fs::read_to_string(&to).unwrap(), "one");
        let _ = fs::remove_dir_all(&folder);
    }
}
