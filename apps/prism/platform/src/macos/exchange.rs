// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Two things of one disk that change their places in one step, so that there
//! is no moment without either.

use std::ffi::{CString, c_char, c_int, c_uint, c_ulong, c_ushort, c_void};
use std::fs;
use std::io;
use std::os::unix::ffi::OsStrExt as _;
use std::os::unix::fs::MetadataExt as _;
use std::path::Path;

/// `struct attrlist` of `<sys/attr.h>`.
#[repr(C)]
struct Asked {
    count: c_ushort,
    reserved: c_ushort,
    common: c_uint,
    volume: c_uint,
    folder: c_uint,
    file: c_uint,
    fork: c_uint,
}

/// What is answered: its length, and `vol_capabilities_attr_t`.
#[repr(C)]
#[derive(Default)]
struct Answered {
    length: u32,
    can: [u32; 4],
    is_said: [u32; 4],
}

#[expect(unsafe_code, reason = "std asks no disk what it can")]
unsafe extern "C" {
    fn getattrlist(
        path: *const c_char,
        asked: *const Asked,
        answer: *mut c_void,
        size: usize,
        options: c_ulong,
    ) -> c_int;
    fn renamex_np(from: *const c_char, to: *const c_char, flags: c_uint) -> c_int;
    fn access(path: *const c_char, how: c_int) -> c_int;
}

const ATTR_BIT_MAP_COUNT: c_ushort = 5;
const ATTR_VOL_INFO: c_uint = 0x8000_0000;
const ATTR_VOL_CAPABILITIES: c_uint = 0x0002_0000;
/// Which of the four words has what the disk's calls can, and the bit for this.
const VOL_CAPABILITIES_INTERFACES: usize = 1;
const VOL_CAP_INT_RENAME_SWAP: u32 = 0x0004_0000;
const RENAME_SWAP: c_uint = 2;
const W_OK: c_int = 2;

/// Whether this person can have what is `at` change places with something in
/// `folder` in one step: both lie on one disk, which can, and neither `at` nor
/// where it lies is for somebody else to change.
pub fn exchanges(at: &Path, folder: &Path) -> bool {
    let disk = |it: &Path| fs::metadata(it).map(|it| it.dev()).ok();
    let Some(around) = at.parent() else {
        return false;
    };
    disk(at).is_some() && disk(at) == disk(folder) && can(at) && changes(at) && changes(around)
}

#[expect(unsafe_code, reason = "std does not say what a person may change")]
fn changes(at: &Path) -> bool {
    let Ok(at) = CString::new(at.as_os_str().as_bytes()) else {
        return false;
    };
    // SAFETY: the path ends in a zero and outlives the call.
    unsafe { access(at.as_ptr(), W_OK) == 0 }
}

/// Whether the disk that `at` lies on exchanges two things in one step: APFS
/// does, and HFS+ and what other systems read do not. One that does not say is
/// taken for one that does not.
#[expect(unsafe_code, reason = "std asks no disk what it can")]
fn can(at: &Path) -> bool {
    let Ok(at) = CString::new(at.as_os_str().as_bytes()) else {
        return false;
    };
    let asked = Asked {
        count: ATTR_BIT_MAP_COUNT,
        reserved: 0,
        common: 0,
        volume: ATTR_VOL_INFO | ATTR_VOL_CAPABILITIES,
        folder: 0,
        file: 0,
        fork: 0,
    };
    let mut answer = Answered::default();
    // SAFETY: the path ends in a zero, `asked` is the list as the header has it,
    // and no more is written than `answer` holds, all three of which outlive the
    // call.
    let ended = unsafe {
        getattrlist(
            at.as_ptr(),
            &raw const asked,
            (&raw mut answer).cast(),
            size_of::<Answered>(),
            0,
        )
    };
    let has = |words: [u32; 4]| words[VOL_CAPABILITIES_INTERFACES] & VOL_CAP_INT_RENAME_SWAP != 0;
    ended == 0 && has(answer.can) && has(answer.is_said)
}

/// Puts `one` where `other` is, and that where `one` was, in one step.
#[expect(unsafe_code, reason = "std has no rename that exchanges")]
pub fn exchange(one: &Path, other: &Path) -> io::Result<()> {
    let one = CString::new(one.as_os_str().as_bytes())?;
    let other = CString::new(other.as_os_str().as_bytes())?;
    // SAFETY: both paths end in a zero and outlive the call.
    let ended = unsafe { renamex_np(one.as_ptr(), other.as_ptr(), RENAME_SWAP) };
    if ended == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::process::{Command, Stdio};
    use std::thread::sleep;
    use std::time::Duration;

    use super::*;

    const PAIR: &str = "EXCHANGES_UNTIL_IT_IS_ENDED";

    /// Does nothing for itself: `whatever_ends_it_both_are_there` begins it.
    #[test]
    fn it_exchanges_until_it_is_ended() {
        let Ok(at) = std::env::var(PAIR) else {
            return;
        };
        let (one, other) = (Path::new(&at).join("one"), Path::new(&at).join("other"));
        loop {
            exchange(&one, &other).unwrap();
        }
    }

    /// Killed at any moment, it leaves each of the two in one place or the
    /// other, whole.
    #[test]
    fn whatever_ends_it_both_are_there() {
        let folder = std::env::temp_dir().join(format!("exchange-cut-{}", std::process::id()));
        let _ = fs::remove_dir_all(&folder);
        for name in ["one", "other"] {
            let deep = folder.join(name).join("Contents/MacOS");
            fs::create_dir_all(&deep).unwrap();
            fs::write(deep.join("is"), name).unwrap();
        }
        let is = |name: &str| fs::read_to_string(folder.join(name).join("Contents/MacOS/is"));
        let (mut stayed, mut changed) = (0, 0);
        let mut was = is("one").unwrap();
        for cut in 0..40_u64 {
            let mut run = Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "system::exchange::tests::it_exchanges_until_it_is_ended",
                ])
                .env(PAIR, &folder)
                .stdout(Stdio::null())
                .spawn()
                .unwrap();
            sleep(Duration::from_micros(20_000 + cut * 731));
            run.kill().unwrap();
            run.wait().unwrap();
            let now = [is("one").unwrap(), is("other").unwrap()];
            let mut both = now.clone();
            both.sort();
            assert_eq!(both, ["one", "other"], "after cut {cut}");
            if now[0] == was {
                stayed += 1
            } else {
                changed += 1
            }
            was.clone_from(&now[0]);
        }
        assert!(stayed > 0 && changed > 0, "{stayed} {changed}");
        fs::remove_dir_all(folder).unwrap();
    }

    /// Nor is anything that is for somebody else to change, or lies where
    /// nobody but them does.
    #[test]
    fn only_what_its_person_may_change_is_exchanged() {
        use std::os::unix::fs::PermissionsExt as _;
        let folder = std::env::temp_dir().join(format!("exchange-whose-{}", std::process::id()));
        let (around, mine) = (folder.join("around"), folder.join("mine"));
        let at = around.join("it");
        fs::create_dir_all(&at).unwrap();
        fs::create_dir_all(&mine).unwrap();
        let lets = |it: &Path, mode| {
            fs::set_permissions(it, fs::Permissions::from_mode(mode)).unwrap();
        };
        assert!(exchanges(&at, &mine));
        for closed in [&at, &around] {
            lets(closed, 0o555);
            assert!(!exchanges(&at, &mine), "{}", closed.display());
            lets(closed, 0o755);
        }
        assert!(!exchanges(&around.join("none"), &mine));
        fs::remove_dir_all(folder).unwrap();
    }

    /// This Mac's own disk does, and one of the kind before it does not, where
    /// nothing is moved, and nor do two disks between them.
    #[test]
    fn only_a_disk_that_can_exchanges() {
        let folder = std::env::temp_dir().join(format!("exchange-{}", std::process::id()));
        let _ = fs::remove_dir_all(&folder);
        let pair = |at: &Path| {
            let (one, other) = (at.join("one"), at.join("other"));
            for it in [&one, &other] {
                fs::create_dir_all(it).unwrap();
                fs::write(it.join("is"), it.file_name().unwrap().as_bytes()).unwrap();
            }
            (one, other)
        };
        let (one, other) = pair(&folder);
        assert!(exchanges(&one, &folder));
        exchange(&one, &other).unwrap();
        assert_eq!(fs::read_to_string(one.join("is")).unwrap(), "other");
        assert_eq!(fs::read_to_string(other.join("is")).unwrap(), "one");

        let (image, disk) = (folder.join("it.dmg"), folder.join("disk"));
        fs::create_dir(&disk).unwrap();
        // Something else on the Mac may hold an image or its disk for a moment.
        const BUSY: Option<i32> = Some(16);
        let hdiutil = |args: &[&str], at: &Path| {
            let runs = || Command::new("hdiutil").args(args).arg(at).output().unwrap();
            let mut ran = runs();
            for _ in 0..40 {
                if ran.status.code() != BUSY {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(250));
                ran = runs();
            }
            assert!(ran.status.success(), "{args:?}: {ran:?}");
        };
        hdiutil(
            &[
                "create", "-quiet", "-ov", "-size", "8m", "-fs", "HFS+", "-volname", "older",
            ],
            &image,
        );
        let on = [
            "attach",
            "-quiet",
            "-nobrowse",
            "-mountpoint",
            disk.to_str().unwrap(),
        ];
        hdiutil(&on, &image);
        let (one, other) = pair(&disk);
        let (can, moved) = (exchanges(&one, &disk), exchange(&one, &other));
        let across = exchanges(&one, &folder) || exchanges(&folder, &disk);
        let stands = fs::read_to_string(one.join("is"));
        hdiutil(&["detach", "-quiet", "-force"], &disk);
        assert!(!can && !across && moved.is_err());
        assert_eq!(stands.unwrap(), "one");
        fs::remove_dir_all(folder).unwrap();
    }
}
