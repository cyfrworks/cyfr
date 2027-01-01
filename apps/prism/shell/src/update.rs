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
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use prism_host::update::{
    Installs, Listing, MAX_MANIFEST_BYTES, MAX_PAGE_BYTES, MAX_UPDATE_BYTES, NotUpdated, Update,
    command, manifest,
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
/// (`package/tauri.sh`), or on a system the app is not packed for.
pub(crate) fn installs(context: &tauri::Context) -> Option<Installs> {
    if !context.config().plugins.0.contains_key("updater") {
        return None;
    }
    if !cfg!(target_os = "linux") {
        return Some(Installs::App);
    }
    let by = [
        ("/usr/bin/apt", Installs::Apt),
        ("/usr/bin/dnf", Installs::Dnf),
    ];
    let there = by.into_iter().find(|(at, _)| Path::new(at).exists());
    there.map(|(_, by)| by)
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
            // The next look may tell more than one that did not come through.
            if let Some(version) = offered(by).await {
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
    let address = update.address.parse().map_err(|_| NotUpdated::NotOurs)?;
    let updater = app
        .updater_builder()
        .endpoints(vec![address])
        .map_err(not_ours)?
        // Which one it becomes is decided already.
        .version_comparator(|_, _| true)
        .build();
    let restored = updater.and_then(|it| it.restore_update(update.announced.clone()));
    let verified = restored.map_err(not_ours)?.ok_or(NotUpdated::NotOurs)?;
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
        verified.install(bytes).map_err(not_installed)?;
    }
    Ok(goes_on)
}

/// Begins the program that is in this one's place now, as this one ends. Only a
/// Mac comes here: on Windows the installer does it, and on Linux the next start
/// (`crate::replaced`).
///
/// It comes before them, who have just asked for it. The framework's own way to
/// start again has it begin behind whatever else is open, and one that began so
/// macOS hands no press in its windows, until its person looks for it in the Dock.
#[cfg(not(target_os = "linux"))]
pub(crate) fn begins() {
    use std::process::{Command, ExitStatus};

    let own = std::env::current_exe().unwrap_or_default();
    // It is the bundle that the system opens, and this lies in its
    // `Contents/MacOS`.
    let Some(bundle) = own.ancestors().nth(3) else {
        return;
    };
    let opened = Command::new("/usr/bin/open").arg("-n").arg(bundle).status();
    if !opened.as_ref().is_ok_and(ExitStatus::success) {
        eprintln!("the newer program did not begin: {opened:?}");
    }
}

/// Where a package lies that the system is to install. It is this person's
/// folder, so that whoever could change what is in it is them already.
fn folder(app: &AppHandle) -> Option<PathBuf> {
    let own = app.path().app_local_data_dir().ok()?;
    Some(own.join("update"))
}

/// Keeps a verified package for the system, and says where.
fn keep(app: &AppHandle, file: &str, bytes: &[u8]) -> std::io::Result<String> {
    let folder = folder(app).ok_or(ErrorKind::NotFound)?;
    match fs::remove_dir_all(&folder) {
        Err(why) if why.kind() != ErrorKind::NotFound => return Err(why),
        _ => own::folder(&folder)?,
    }
    let at = folder.join(file);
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
        Error::PreviousAppNotRestored(at) => NotUpdated::Moved(at),
        Error::Io(why) if why.kind() == ErrorKind::StorageFull => NotUpdated::NoRoom,
        _ => NotUpdated::NotInstalled,
    }
}
