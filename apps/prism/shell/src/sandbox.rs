// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: each page's process is shut in by the engine, or no page is given
//! anything.
//!
//! WebKitGTK builds that wall only where it is asked to before it starts. So
//! the program first becomes itself once more, with the asking in its
//! environment. Whether the wall stands is then read from outside of it: as a
//! page first calls, its process has to be in namespaces of its own and under a
//! filter of system calls. The engine leaves the wall out without a word where
//! it takes the system for one that cannot have it.
//!
//! Where the wall cannot be built at all, the engine ends the whole program. So
//! until a page was seen to be shut in there is a witness: the program a second
//! time, which waits for that word, and says why there is no window where the
//! first is gone without it.

use std::collections::HashMap;
use std::ffi::OsStr;
use std::io::{self, Read as _, Write as _};
use std::os::unix::process::CommandExt as _;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};
use std::{env, fs, process, thread};

use gtk::prelude::{DialogExt as _, GtkWindowExt as _, MessageDialogExt as _};
use prism_host::refusals::Fault;
use tauri::{Manager as _, Webview};

use crate::Shell;

/// What the engine reads as it starts. The one has it build the wall, and the
/// other has it build none, whatever else it is told.
const FORCED: &str = "WEBKIT_FORCE_SANDBOX";
const FORBIDDEN: &str = "WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS";

/// The program's one argument where it is the witness. What a desktop starts it
/// with is a link.
const WITNESS: &str = "--witness";

/// What the witness is told. Where it is told nothing, the program is gone.
const WELL: &[u8] = b"well";
const OPEN: &[u8] = b"open";

/// Before there is an engine, or a window: the program goes on from here with
/// the wall asked for.
pub(crate) fn begin() {
    if env::args_os().nth(1).as_deref() == Some(OsStr::new(WITNESS)) {
        witness();
    }
    let is_forced = env::var_os(FORCED).is_some_and(|it| it == "1");
    if is_forced && env::var_os(FORBIDDEN).is_none() {
        return;
    }
    let again = env::current_exe().map(|program| {
        let mut program = Command::new(program);
        let program = program.args(env::args_os().skip(1));
        program.env(FORCED, "1").env_remove(FORBIDDEN).exec()
    });
    let (Ok(why) | Err(why)) = again;
    eprintln!("the program could not start itself again: {why}");
    process::exit(1);
}

/// Who says why there is no window, for as long as that may be needed.
pub(crate) struct Sandbox(Mutex<Option<Child>>);

impl Sandbox {
    /// From before the first page.
    pub(crate) fn watched() -> Self {
        let witness = summon();
        if let Err(why) = &witness {
            eprintln!("nobody watches whether a page opens: {why}");
        }
        Self(Mutex::new(witness.ok()))
    }

    fn witness(&self) -> Option<Child> {
        let mut witness = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        witness.take()
    }

    /// There is a page, or its person wants none.
    pub(crate) fn is_well(&self) {
        if let Some(mut witness) = self.witness() {
            tell(&mut witness, WELL);
            let _ = witness.wait();
        }
    }

    /// A page is not shut in. The witness says so, and goes on by itself.
    fn is_open(&self) {
        match self.witness().map_or_else(summon, Ok) {
            Ok(mut witness) => tell(&mut witness, OPEN),
            Err(why) => eprintln!("nobody can say that no page opens: {why}"),
        }
    }
}

/// How long a page's process may take to end, once it has begun to. On a busy
/// computer that is a good part of a second.
const ENDS: Duration = Duration::from_secs(5);

/// Lets a page be given something, once every page's process is shut in. Where
/// one is not, the program ends, and so it does where that cannot be told. A
/// page goes as the next one comes: of one that is about to end little can be
/// read, so it is looked at again until it did, and nothing is given meanwhile.
/// Where it is this very page that went, it `is_there` no more, and is given
/// nothing.
pub(crate) fn admit(page: &Webview, is_there: impl Fn() -> bool) -> Result<(), Fault> {
    let sandbox = page.state::<Sandbox>();
    let until = Instant::now() + ENDS;
    loop {
        match open_pages() {
            Ok(open) if open.is_empty() => {
                sandbox.is_well();
                return Ok(());
            }
            Err(_) if !is_there() => return Err(Fault::NotGranted),
            Err(_) if Instant::now() < until => thread::sleep(Duration::from_millis(20)),
            found => {
                eprintln!("a page's process is not shut in: {found:?}");
                sandbox.is_open();
                page.state::<Shell>().quit(1);
                return Err(Fault::NotGranted);
            }
        }
    }
}

/// What `/proc` says of a process.
struct Process {
    name: String,
    parent: u32,
    is_filtered: bool,
    /// Whether nothing of it runs any more, though it is there by its name until
    /// whoever started it has looked after it. What is said of a process is said
    /// of its first thread. That one has no memory once it ended, and may have
    /// left others behind, which go on: only as the last one it is the end of
    /// all. It gets none back, and nobody is left to start another.
    is_over: bool,
}

impl Process {
    fn of(id: u32) -> Option<Self> {
        Self::read(&fs::read_to_string(format!("/proc/{id}/status")).ok()?)
    }

    fn read(status: &str) -> Option<Self> {
        let of = |field: &str| {
            let line = status.lines().find_map(|line| line.strip_prefix(field));
            line.map(str::trim)
        };
        Some(Self {
            name: of("Name:")?.to_owned(),
            parent: of("PPid:")?.parse().ok()?,
            is_filtered: of("Seccomp:")? == "2",
            is_over: of("VmSize:").is_none()
                && of("State:")?.starts_with(['Z', 'X'])
                && of("Threads:")? == "1",
        })
    }
}

/// The processes of this program's pages that are not shut in. That there is
/// none at all is a fault: a page calls from one.
fn open_pages() -> io::Result<Vec<u32>> {
    let mut all = HashMap::new();
    for entry in fs::read_dir("/proc")? {
        let entry = entry?;
        let Some(id) = entry.file_name().to_str().and_then(|it| it.parse().ok()) else {
            continue;
        };
        // One that ended meanwhile is nobody's.
        if let Some(process) = Process::of(id) {
            all.insert(id, process);
        }
    }
    let (mut shut, mut open) = (0, Vec::new());
    for id in pages_of(process::id(), &all) {
        match is_apart(id) {
            Ok(true) if all[&id].is_filtered => shut += 1,
            Ok(_) => open.push(id),
            // It ended while this looked at it.
            Err(_) if Process::of(id).is_none_or(|it| it.is_over) => {}
            Err(why) => return Err(why),
        }
    }
    if shut == 0 && open.is_empty() {
        return Err(io::ErrorKind::NotFound.into());
    }
    Ok(open)
}

/// The engine's processes for pages, among `all`, that `program` has started.
fn pages_of(program: u32, all: &HashMap<u32, Process>) -> Vec<u32> {
    // The system keeps 15 characters of a name.
    const PAGE: &str = "WebKitWebProces";
    let is_its = |id: &u32| {
        let mut parents = std::iter::successors(Some(*id), |id| Some(all.get(id)?.parent));
        parents.any(|id| id == program)
    };
    let pages = all.iter();
    let pages = pages.filter(|(_, process)| process.name == PAGE && !process.is_over);
    pages.map(|(id, _)| *id).filter(is_its).collect()
}

/// Whether the process sees other files, processes and networks than this one.
fn is_apart(id: u32) -> io::Result<bool> {
    let of =
        |id: &str, space: &str| fs::read_link(Path::new("/proc").join(id).join("ns").join(space));
    for space in ["mnt", "net", "pid"] {
        if of(&id.to_string(), space)? == of("self", space)? {
            return Ok(false);
        }
    }
    Ok(true)
}

fn summon() -> io::Result<Child> {
    let mut program = Command::new(env::current_exe()?);
    program.arg(WITNESS).stdin(Stdio::piped()).spawn()
}

fn tell(witness: &mut Child, word: &[u8]) {
    if let Some(mut hears) = witness.stdin.take() {
        // One that is gone needs no telling.
        let _ = hears.write_all(word);
    }
}

/// Waits for the word that all is well, and says why there is no window where
/// another came, or none.
fn witness() -> ! {
    let mut heard = Vec::new();
    let _ = io::stdin().read_to_end(&mut heard);
    if heard != WELL && gtk::init().is_ok() {
        let why = kept_from().or_else(|| {
            let is_open = heard == OPEN;
            is_open.then(|| "The web engine doesn’t use one here.".to_owned())
        });
        let says = match why {
            Some(why) => format!(
                "CYFR runs each page in a sandbox, so a broken page can’t reach your files. \
                 It opens no page without one.\n\n{why}\n\n\
                 Use this CYFR in a browser in the meantime."
            ),
            None => "It stopped before its window appeared. The system’s log says more: \
                     journalctl --user"
                .to_owned(),
        };
        eprintln!("CYFR didn’t open. {says}");
        // GTK may load an icon by the very program that is missing, and ends
        // with it: there is none here, and no title bar with its own.
        let dialog = gtk::MessageDialog::new(
            None::<&gtk::Window>,
            gtk::DialogFlags::empty(),
            gtk::MessageType::Other,
            gtk::ButtonsType::Close,
            "CYFR didn’t open",
        );
        dialog.set_title("CYFR");
        dialog.set_decorated(false);
        dialog.set_secondary_text(Some(&says));
        dialog.run();
    }
    process::exit(0);
}

/// What keeps the engine from having a sandbox, as far as the system says it.
fn kept_from() -> Option<String> {
    const WALLS: &str = "bwrap";
    const PROXY: &str = "xdg-dbus-proxy";
    let all_apart = [
        "--ro-bind",
        "/",
        "/",
        "--proc",
        "/proc",
        "--dev",
        "/dev",
        "--unshare-all",
    ];
    let Ok(tried) = Command::new(WALLS).args(all_apart).arg("true").output() else {
        return Some("The package bubblewrap is missing.".to_owned());
    };
    if Command::new(PROXY).arg("--version").output().is_err() {
        return Some(format!("The package {PROXY} is missing."));
    }
    let said = String::from_utf8_lossy(&tried.stderr);
    let refused = said.trim().trim_start_matches("bwrap: ");
    (!tried.status.success()).then(|| format!("This system doesn’t allow one: {refused}."))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn process(name: &str, parent: u32) -> Process {
        running(
            name,
            parent,
            "State:\tS (sleeping)\nVmSize:\t9 kB\nThreads:\t4\n",
        )
    }

    fn running(name: &str, parent: u32, how: &str) -> Process {
        let status = format!("Name:\t{name}\nPPid:\t{parent}\n{how}Seccomp:\t2\n");
        Process::read(&status).unwrap()
    }

    #[test]
    fn a_page_is_found_below_what_the_engine_starts() {
        let all = HashMap::from([
            (1, process("systemd", 0)),
            (10, process("prism", 1)),
            (11, process("bwrap", 10)),
            (12, process("bwrap", 11)),
            (13, process("WebKitWebProces", 12)),
            (14, process("WebKitNetworkPr", 10)),
            // Another program's, and one whose parent is gone.
            (20, process("epiphany", 1)),
            (21, process("WebKitWebProces", 20)),
            (22, process("WebKitWebProces", 99)),
        ]);
        assert_eq!(pages_of(10, &all), [13]);
        assert!(pages_of(14, &all).is_empty());
        assert!(all[&13].is_filtered);
        // One that is ending is a page, and so is one whose first thread ended,
        // for as long as another goes on.
        for (how, pages) in [
            ("State:\tR (running)\nThreads:\t1\n", &[2][..]),
            ("State:\tZ (zombie)\nThreads:\t2\n", &[2]),
            ("State:\tZ (zombie)\nThreads:\t1\n", &[]),
        ] {
            let page = running("WebKitWebProces", 1, how);
            assert_eq!(pages_of(1, &HashMap::from([(2, page)])), pages);
        }
        assert!(Process::read("Name:\tprism\n").is_none());
    }

    #[test]
    fn this_process_is_not_apart_from_itself() {
        assert!(!is_apart(process::id()).unwrap());
        // No page is a fault, and not all of them shut in.
        assert!(open_pages().is_err());

        // What goes by a page's name and is not shut in is found while it runs.
        // One that ended is no page, though nobody has looked after it yet.
        let folder = env::temp_dir().join(format!("prism-pages-{}", process::id()));
        fs::create_dir(&folder).unwrap();
        let program = folder.join("WebKitWebProcess");
        std::os::unix::fs::symlink("/bin/sh", &program).unwrap();
        let starts = || {
            let mut page = Command::new(&program);
            let page = page.args(["-c", "read word"]).stdin(Stdio::piped());
            page.spawn().unwrap()
        };
        let (mut stays, mut goes) = (starts(), starts());
        let mut both = [stays.id(), goes.id()];
        both.sort_unstable();
        let until = Instant::now() + Duration::from_secs(10);
        // Each goes by its name a moment after it began.
        while {
            let mut open = open_pages().unwrap_or_default();
            open.sort_unstable();
            open != both
        } {
            assert!(Instant::now() < until, "a page that runs is not found");
        }
        drop(goes.stdin.take());
        // Little can be read of one while it ends, and it is looked at again (`admit`).
        while open_pages().ok().as_deref() != Some(&[stays.id()]) {
            assert!(Instant::now() < until, "one that ended is taken for a page");
        }
        drop(stays.stdin.take());
        for mut page in [stays, goes] {
            page.wait().unwrap();
        }
        fs::remove_dir_all(folder).unwrap();
    }
}
