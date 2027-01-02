// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The program's own update: once a day it asks which release is the newest,
//! and becomes it where its person says so. Which one that is, what they are
//! asked, and what is taken is the host's (`prism_host::update`).
//!
//! No WebView can call any of it. On Linux the system installs the app: the
//! package is fetched and verified here all the same, and its person is given
//! the command that installs that very file.

use std::fs;
use std::io::{Error as IoError, ErrorKind, Write as _};
use std::path::{Path, PathBuf};
#[cfg(target_os = "macos")]
use std::process::{Command, ExitStatus};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use prism_host::update::{
    Installs, Listing, MAX_MANIFEST_BYTES, MAX_PAGE_BYTES, MAX_UPDATE_BYTES, NotUpdated, SAYS,
    Update, command, manifest,
};
use prism_platform::own;
use reqwest::Client;
use semver::Version;
use tauri::async_runtime::JoinHandle;
use tauri::{AppHandle, Manager as _};
use tauri_plugin_updater::{Error, UpdaterExt as _};

use crate::Shell;

const EVERY: Duration = Duration::from_hours(24);
/// The longest that a page of the list or a manifest takes, and an update.
const WORDS_WITHIN: Duration = Duration::from_secs(60);
const UPDATE_WITHIN: Duration = Duration::from_mins(30);

/// Who installs the app here. None where nobody could say that a newer one is
/// CYFR's, since this program was built without a key to know an update by
/// (`package/tauri.sh`), or on Linux where no package of ours brought it.
pub(crate) fn installs(context: &tauri::Context) -> Option<Installs> {
    if !context.config().plugins.0.contains_key("updater") {
        return None;
    }
    if !cfg!(target_os = "linux") {
        return Some(Installs::App);
    }
    let said = fs::read_to_string(SAYS).ok()?;
    Installs::by_package(&said)
}

/// Looks for a newer release now, and then once a day.
pub(crate) fn watch(app: AppHandle, by: Installs) {
    app.manage(by);
    tauri::async_runtime::spawn(async move {
        // What was fetched for the system is installed by now, or is not
        // going to be.
        if let Some(folder) = folder(&app) {
            let _ = fs::remove_dir_all(folder);
        }
        // Only what the look at the start finds is asked about by itself.
        let mut at_start = true;
        loop {
            let newest = offered(by).await;
            #[cfg(windows)]
            if at_start {
                clears_installers(&std::env::temp_dir(), &app.package_info().name);
            }
            // The next look may tell more than one that did not come through.
            if let Some(version) = newest {
                app.state::<Shell>()
                    .with(|homes, now| homes.newer(version, at_start, now));
            }
            at_start = false;
            tokio::time::sleep(EVERY).await;
        }
    });
}

async fn offered(by: Installs) -> Option<Version> {
    let client = client()?;
    let mut listing = Listing::default();
    while let Some(page) = listing.next() {
        let page = fetch(&client, &page, MAX_PAGE_BYTES, WORDS_WITHIN).await?;
        listing.add(&page).ok()?;
    }
    listing.offered(by)
}

/// Whoever asks by TLS alone, wherever an answer sends them. GitHub answers
/// nobody who does not say what they are.
fn client() -> Option<Client> {
    let client = Client::builder().https_only(true).user_agent("CYFR");
    client.build().ok()
}

/// All that `address` answers, where it is no more than `most` and is there
/// `within` that time.
async fn fetch(client: &Client, address: &str, most: usize, within: Duration) -> Option<Vec<u8>> {
    let whole = async {
        let mut answer = client.get(address).send().await?.error_for_status()?;
        let mut bytes = Vec::new();
        while let Some(more) = answer.chunk().await? {
            if bytes.len() + more.len() > most {
                return Ok(None);
            }
            bytes.extend_from_slice(&more);
        }
        Ok::<_, reqwest::Error>(Some(bytes))
    };
    match tokio::time::timeout(within, whole).await {
        Ok(Ok(Some(bytes))) => return Some(bytes),
        Ok(Ok(None)) => eprintln!("{address} is of more than {most} bytes"),
        Ok(Err(why)) => eprintln!("{address} did not answer: {why}"),
        Err(_) => eprintln!("{address} was not there within {within:?}"),
    }
    None
}

/// The update that is being taken, where there is one.
#[derive(Default)]
pub(crate) struct Updates(Mutex<Option<JoinHandle<()>>>);

impl Updates {
    /// Its person said yes to `version`.
    pub(crate) fn take(&self, shell: &Shell, version: Version) {
        let app = shell.app().clone();
        let taking = tauri::async_runtime::spawn(async move {
            let became = become_it(&app, &version).await;
            let shell = app.state::<Shell>();
            match became {
                Ok(true) => shell.give_way(),
                Ok(false) => {}
                Err(why) => shell.with(|homes, now| homes.not_updated(&why, now)),
            }
        });
        if let Some(before) = self.replace(Some(taking)) {
            before.abort();
        }
    }

    /// They closed the page while it was fetched.
    pub(crate) fn stop(&self) {
        if let Some(taking) = self.replace(None) {
            taking.abort();
        }
    }

    fn replace(&self, by: Option<JoinHandle<()>>) -> Option<JoinHandle<()>> {
        std::mem::replace(
            &mut self.0.lock().unwrap_or_else(PoisonError::into_inner),
            by,
        )
    }
}

/// Puts `version` in this program's place, which on Windows ends it, and says
/// whether it is there. It is not where its person thought better of it, nor
/// where they are to have the system do it.
async fn become_it(app: &AppHandle, version: &Version) -> Result<bool, NotUpdated> {
    let by = *app.state::<Installs>();
    #[cfg(target_os = "macos")]
    let newer = beside(app)?;
    let client = client().ok_or(NotUpdated::NotFetched)?;
    let said = manifest(version);
    let said = fetch(&client, &said, MAX_MANIFEST_BYTES, WORDS_WITHIN).await;
    let said = said.ok_or(NotUpdated::NotFetched)?;
    let update = Update::of(version, by, &said).ok_or(NotUpdated::NotOurs)?;
    let bytes = fetch(&client, &update.address, MAX_UPDATE_BYTES, UPDATE_WITHIN);
    let bytes = bytes.await.ok_or(NotUpdated::NotFetched)?;

    // The framework's updater is told what it is and asks nobody. It holds
    // it to the key in this program, and to the version in the signature.
    let not_ours = |why: Error| {
        eprintln!("the update was not taken: {why}");
        NotUpdated::NotOurs
    };
    let verified = known(app, &update, None).map_err(not_ours)?;
    let verified = verified.ok_or(NotUpdated::NotOurs)?;
    verified.verify(&bytes).map_err(not_ours)?;
    if !update.is_ours() {
        return Err(NotUpdated::NotOurs);
    }

    if by != Installs::App {
        let at = keep(app, &update.file, &bytes).map_err(not_kept)?;
        let command = command(&at, by).ok_or(NotUpdated::NotInstalled)?;
        app.state::<Shell>()
            .with(|homes, now| homes.fetched(command, now).1);
        return Ok(false);
    }
    let mut goes_on = false;
    app.state::<Shell>().with(|homes, now| {
        let (installs, acts) = homes.installs(now);
        goes_on = installs;
        acts
    });
    if goes_on {
        #[cfg(target_os = "macos")]
        exchanged(app, &update, bytes, &newer)?;
        // The installer opens the newer app, which is before them by their press here.
        #[cfg(windows)]
        prism_platform::hands_on_front();
        #[cfg(not(target_os = "macos"))]
        verified.install(bytes).map_err(not_installed)?;
    }
    Ok(goes_on)
}

/// The update as the framework has it, for the app that is at `place`, or for
/// this one.
fn known(
    app: &AppHandle,
    update: &Update,
    place: Option<&Path>,
) -> Result<Option<tauri_plugin_updater::Update>, Error> {
    let mut builder = app
        .updater_builder()
        .endpoints(vec![update.address.parse()?])?
        // Which one it becomes is decided already.
        .version_comparator(|_, _| true);
    if let Some(place) = place {
        builder = builder.executable_path(place);
    }
    builder.build()?.restore_update(update.announced.clone())
}

/// This app, as a Mac has it: a folder, with this program in its
/// `Contents/MacOS`.
#[cfg(target_os = "macos")]
fn bundle() -> Option<PathBuf> {
    let own = std::env::current_exe().ok()?;
    own.ancestors().nth(3).map(Path::to_owned)
}

/// Where the newer app is laid before it takes this one's place, in this
/// person's folder. Not where the two could not change places in one step:
/// on another disk, on one that cannot, or where the app is somebody else's to
/// change.
#[cfg(target_os = "macos")]
fn beside(app: &AppHandle) -> Result<PathBuf, NotUpdated> {
    let folder = emptied(app).map_err(not_kept)?;
    let can = bundle().is_some_and(|it| prism_platform::exchanges(&it, &folder));
    let newer = folder.join("CYFR.app");
    can.then_some(newer).ok_or(NotUpdated::NotHere)
}

/// Lays the newer app at `newer`, whole, on the disk and looked through, and has
/// the two change places in one step. So whatever cuts it off, the power too,
/// leaves one or the other. What stays at `newer` is this app then, which goes as
/// the newer one starts.
#[cfg(target_os = "macos")]
fn exchanged(
    app: &AppHandle,
    update: &Update,
    bytes: Vec<u8>,
    newer: &Path,
) -> Result<(), NotUpdated> {
    let bundle = bundle().ok_or(NotUpdated::NotInstalled)?;
    fs::create_dir(newer).map_err(not_kept)?;
    let place = newer.join("Contents/MacOS/prism");
    let known = known(app, update, Some(&place)).map_err(not_installed)?;
    let known = known.ok_or(NotUpdated::NotInstalled)?;
    known.install(bytes).map_err(not_installed)?;
    flushed(newer).map_err(not_kept)?;
    let mut codesign = Command::new("/usr/bin/codesign");
    let looks = codesign
        .args(["--verify", "--deep", "--strict"])
        .arg(newer)
        .status();
    if !looks.is_ok_and(|it| it.success()) {
        eprintln!("the newer app is not whole");
        return Err(NotUpdated::NotInstalled);
    }
    prism_platform::exchange(newer, &bundle).map_err(not_kept)?;
    // So the system looks at its icon and its links again.
    let _ = Command::new("/usr/bin/touch").arg(&bundle).status();
    Ok(())
}

/// Returns once all that is in `at` is on the disk, and it too.
#[cfg(target_os = "macos")]
fn flushed(at: &Path) -> std::io::Result<()> {
    if fs::symlink_metadata(at)?.is_dir() {
        for it in fs::read_dir(at)? {
            flushed(&it?.path())?;
        }
    }
    fs::File::open(at)?.sync_all()
}

/// Takes the installers of the updates before out of `temp`, where the framework leaves
/// each in a folder of its own (`make_temp_dir` of its updater). Of such a folder only
/// the installer goes, and the folder once nothing is left in it: whatever else lies
/// there is somebody's. Where one still runs, as it has just opened this app, it goes
/// the next time.
#[cfg(any(windows, test))]
fn clears_installers(temp: &Path, app: &str) {
    let folders = fs::read_dir(temp).into_iter().flatten().flatten();
    for it in folders {
        let name = it.file_name();
        let of = name.to_str().and_then(|name| name.split_once("-updater-"));
        let Some((of, _)) = of.filter(|(of, _)| of.starts_with(&format!("{app}-"))) else {
            continue;
        };
        let _ = fs::remove_file(it.path().join(format!("{of}-installer.exe")));
        let _ = fs::remove_dir(it.path());
    }
}

/// Begins the program that is in this one's place now, as this one ends. Only a
/// Mac comes here: on Windows the installer does it, and on Linux the next start
/// (`crate::replaced`).
///
/// It comes before them, who have just asked for it. The framework's own way to
/// start again has it begin behind whatever else is open.
#[cfg(target_os = "macos")]
pub(crate) fn begins() {
    let Some(bundle) = bundle() else {
        return;
    };
    let opened = Command::new("/usr/bin/open").arg("-n").arg(bundle).status();
    if !opened.as_ref().is_ok_and(ExitStatus::success) {
        eprintln!("the newer program did not begin: {opened:?}");
    }
}

/// Where a package lies that the system is to install, and on a Mac the newer app
/// until it takes this one's place. It is this person's
/// folder, so that whoever could change what is in it is them already.
fn folder(app: &AppHandle) -> Option<PathBuf> {
    let own = app.path().app_local_data_dir().ok()?;
    Some(own.join("update"))
}

/// That folder, with nothing in it.
fn emptied(app: &AppHandle) -> std::io::Result<PathBuf> {
    let folder = folder(app).ok_or(ErrorKind::NotFound)?;
    match fs::remove_dir_all(&folder) {
        Err(why) if why.kind() != ErrorKind::NotFound => return Err(why),
        _ => own::folder(&folder)?,
    }
    Ok(folder)
}

/// Keeps a verified package for the system, and says where.
fn keep(app: &AppHandle, file: &str, bytes: &[u8]) -> std::io::Result<String> {
    let at = emptied(app)?.join(file);
    own::file(&at)?.write_all(bytes)?;
    Ok(at.to_str().ok_or(ErrorKind::InvalidFilename)?.to_owned())
}

fn not_kept(why: IoError) -> NotUpdated {
    eprintln!("the update could not be kept: {why}");
    if why.kind() == ErrorKind::StorageFull {
        NotUpdated::NoRoom
    } else {
        NotUpdated::NotInstalled
    }
}

fn not_installed(why: Error) -> NotUpdated {
    eprintln!("the update was not installed: {why}");
    match why {
        Error::Io(why) if why.kind() == ErrorKind::StorageFull => NotUpdated::NoRoom,
        _ => NotUpdated::NotInstalled,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::rest::testing::Folder;

    #[test]
    fn the_installers_of_before_go_and_nothing_else_does() {
        let temp = Folder::new("installers");
        let lay = |folder: &str, file: &str| {
            let folder = temp.0.join(folder);
            fs::create_dir_all(&folder).unwrap();
            fs::write(folder.join(file), b"").unwrap();
            folder.join(file)
        };
        let of_before = lay("CYFR-0.5.0-updater-a1B2c3", "CYFR-0.5.0-installer.exe");
        // One that somebody put a file of theirs beside.
        let beside = lay(
            "CYFR-0.5.1-beta.1-updater-x",
            "CYFR-0.5.1-beta.1-installer.exe",
        );
        let kept = [
            lay("CYFR-0.5.1-beta.1-updater-x", "theirs.txt"),
            lay("CYFR-notes-updater-plan", "theirs.txt"),
            lay("CYFRs-0.5.0-updater-x", "CYFRs-0.5.0-installer.exe"),
            lay("CYFR-0.5.0", "CYFR-0.5.0-installer.exe"),
        ];
        clears_installers(&temp.0, "CYFR");
        assert!(!of_before.parent().unwrap().exists());
        assert!(!beside.exists());
        for kept in kept {
            assert!(kept.exists(), "{}", kept.display());
        }
    }
}
