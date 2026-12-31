// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The program's own update: once a day it asks which release is the newest,
//! and becomes it where its person says so. Which one that is, and what is
//! asked, is the host's (`prism_host::update`).
//!
//! No WebView can call any of it. On Linux the system installs the app, and
//! its person is told how.

use std::path::Path;
use std::time::Duration;

use prism_host::update::{Listing, NotUpdated, command, is_ours, manifest};
use reqwest::{Client, ClientBuilder};
use semver::Version;
use tauri::plugin::TauriPlugin;
use tauri::{AppHandle, Manager as _, Wry};
use tauri_plugin_updater::{Config, UpdaterExt as _};

use crate::Shell;

const EVERY: Duration = Duration::from_hours(24);

/// How the updater's own requests and ours are made: never but by TLS,
/// wherever an answer sends them, and none waits for ever.
fn client(builder: ClientBuilder) -> ClientBuilder {
    builder
        .https_only(true)
        .connect_timeout(Duration::from_secs(20))
        .read_timeout(Duration::from_secs(60))
}

/// The updater, in a program that was built with a key to know an update by
/// (`package/tauri.sh`). One that was not looks for none.
pub(crate) fn plugin(context: &tauri::Context) -> Option<TauriPlugin<Wry, Config>> {
    let has_key = context.config().plugins.0.contains_key("updater");
    has_key.then(|| tauri_plugin_updater::Builder::new().build())
}

/// Looks for a newer release now, and then once a day.
pub(crate) fn watch(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        loop {
            // The next look may tell more than one that did not come through.
            if let Some(version) = newest().await {
                let by_apt = Path::new("/etc/debian_version").exists();
                let command = cfg!(target_os = "linux").then(|| command(&version, by_apt));
                app.state::<Shell>()
                    .with(|homes, now| homes.newer(version, command, now));
            }
            tokio::time::sleep(EVERY).await;
        }
    });
}

async fn newest() -> Option<Version> {
    // GitHub answers nobody who does not say what they are.
    let client = client(Client::builder()).user_agent("CYFR").build().ok()?;
    let mut listing = Listing::default();
    while let Some(page) = listing.next() {
        let page = client.get(page).send().await.ok()?;
        let page = page.error_for_status().ok()?.bytes().await.ok()?;
        listing.add(&page).ok()?;
    }
    listing.newest()
}

/// Its person said yes to `version`.
pub(crate) fn take(shell: &Shell, version: Version) {
    let app = shell.app().clone();
    tauri::async_runtime::spawn(async move {
        let became = become_it(&app, &version).await;
        let shell = app.state::<Shell>();
        match became {
            Ok(()) => shell.restart(),
            Err(why) => shell.with(|homes, now| homes.not_updated(version, why, now)),
        }
    });
}

/// Puts `version` in this program's place, which on Windows ends it.
async fn become_it(app: &AppHandle, version: &Version) -> Result<(), NotUpdated> {
    let manifest = manifest(version).parse().expect("it is an address");
    let updater = app
        .updater_builder()
        .configure_client(client)
        .endpoints(vec![manifest])
        .and_then(|it| it.build());
    let found = updater.map_err(not_fetched)?.check().await;
    // Of a release that says it is no newer than this program there is none.
    let update = found.map_err(not_fetched)?.ok_or(NotUpdated::NotOurs)?;
    let app = update.download(|_, _| {}, || {}).await.map_err(|why| {
        eprintln!("the update was not taken: {why}");
        match why {
            tauri_plugin_updater::Error::Reqwest(_) | tauri_plugin_updater::Error::Network(_) => {
                NotUpdated::NotFetched
            }
            _ => NotUpdated::NotOurs,
        }
    })?;
    // What the signature says of itself is verified by now.
    if !is_ours(&update.signature, version) {
        return Err(NotUpdated::NotOurs);
    }
    update.install(app).map_err(|why| {
        eprintln!("the update was not installed: {why}");
        NotUpdated::NotInstalled
    })
}

fn not_fetched(why: tauri_plugin_updater::Error) -> NotUpdated {
    eprintln!("the update was not found: {why}");
    NotUpdated::NotFetched
}
