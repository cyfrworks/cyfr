// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The windows around `prism-host`: it makes the two WebViews, carries what
//! passes between them and the host, and does what the host says, in order.
//! It decides nothing.
//!
//! What a system brings is `prism-platform`'s, and the network
//! `prism-net`'s.
#![forbid(unsafe_code)]

#[cfg(mobile)]
compile_error!("on a handheld the system surface is a view of the platform's own, not a window");

mod commands;
mod computer;
#[cfg(target_os = "linux")]
mod contexts;
mod links;
pub mod menu;
mod notice;
#[cfg(target_os = "linux")]
mod popups;
#[cfg(target_os = "linux")]
mod press;
mod presses;
mod refuse;
#[cfg(target_os = "linux")]
mod replaced;
mod rest;
#[cfg(target_os = "linux")]
mod sandbox;
mod shell;
mod store;
pub mod tray;
mod update;
pub mod windows;

use std::sync::Arc;

#[cfg(target_os = "linux")]
use prism_host::app::NAME;
use prism_host::outside::{Clock, SystemClock};
use prism_host::store::Store;
use tauri::{Manager as _, RunEvent};

use shell::Shell;
use store::OnDisk;

/// Runs the program until it is quit.
pub fn run() {
    prism_net::provide();
    #[cfg(target_os = "linux")]
    {
        // The witness is started as this program is, and goes no further.
        sandbox::begin();
        press::begin();
        replaced::begin();
        // Each window says whose it is by this, and has the entry's picture so.
        gtk::glib::set_prgname(Some(NAME));
        if !press::is_given() {
            windows::starts_unasked();
        }
    }
    let context = tauri::generate_context!();
    #[cfg(windows)]
    prism_platform::finishes(&context.package_info().version.to_string());
    let installs = update::installs(&context);
    let app = tauri::Builder::default().manage(links::Early::new());
    // A Mac starts a program once by itself.
    #[cfg(not(target_os = "macos"))]
    let app = app.plugin(links::one_program());
    let app = match installs {
        Some(_) => app.plugin(tauri_plugin_updater::Builder::new().build()),
        None => app,
    };
    #[cfg(target_os = "macos")]
    let app = app.on_web_content_process_terminate(|webview| windows::ended(&webview.window()));
    let app = app
        .invoke_handler(tauri::generate_handler![
            commands::bridge_post,
            commands::bridge_listen,
            commands::system_listen,
            commands::system_verdict,
            commands::system_submit,
            commands::system_answer,
            commands::system_closed,
            commands::system_call,
        ])
        .on_menu_event(|app, event| menu::pressed(app, &event))
        .setup(move |app| {
            #[cfg(target_os = "linux")]
            {
                app.wry_plugin(contexts::Contexts);
                app.manage(sandbox::Sandbox::watched());
            }
            app.manage(menu::Waiting::default());
            #[cfg(target_os = "macos")]
            app.set_menu(menu::bar(app.handle())?)?;
            let clock: Arc<dyn Clock> = Arc::new(SystemClock::start());
            let folder = app.path().app_local_data_dir()?;
            let platform = prism_platform::open(&folder, clock.clone());
            let (store, kept) = Store::open(OnDisk(folder));
            let account = kept.as_ref().ok().and_then(|kept| kept.account.clone());
            rest::begin(app.handle())?;
            app.manage(Shell::new(
                app.handle().clone(),
                clock,
                platform,
                store,
                account,
            ));
            notice::begin(app.handle());
            #[cfg(windows)]
            windows::hears_the_front(app.handle());
            #[cfg(target_os = "macos")]
            windows::hears_the_dock(app.handle());
            app.state::<Shell>().begin(kept);
            if let Some(by) = installs {
                update::watch(app.handle().clone(), by);
            }
            Ok(())
        })
        .build(context)
        .expect("the program can be started");
    app.run(|app, event| match event {
        // The framework ends a program that has no window. This one has none
        // between one surface and the next, and ends when it is quit.
        RunEvent::ExitRequested { api, .. } if !app.state::<Shell>().is_quit() => {
            api.prevent_exit();
        }
        // Its person pressed on it in the Dock, which brings the program before them
        // and no window of it.
        #[cfg(target_os = "macos")]
        RunEvent::Reopen { .. } => windows::comes(app, None),
        // The one that lies in its place by now.
        RunEvent::Exit if app.state::<Shell>().gives_way() => {
            #[cfg(target_os = "linux")]
            replaced::begins(app);
            #[cfg(not(target_os = "linux"))]
            update::begins();
        }
        #[cfg(target_os = "macos")]
        RunEvent::Opened { urls } => {
            for url in urls {
                links::came(app, Some(url.into()), None);
            }
        }
        RunEvent::WindowEvent { label, event, .. } => windows::happened(app, &label, &event),
        _ => {}
    });
}
