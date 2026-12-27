// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The windows around `prism-host`: it makes the two WebViews, carries what
//! passes between them and the host, and does what the host says, in order.
//! It decides nothing.
//!
//! What a platform and a network bring is given to it (`Parts`).
#![forbid(unsafe_code)]

#[cfg(mobile)]
compile_error!("on a handheld the system surface is a view of the platform's own, not a window");

pub mod absent;
mod commands;
mod shell;
mod windows;

use std::sync::Arc;

use prism_host::keys::{Holder, Presence, PublicKey};
use prism_host::lock::LockWatch;
use prism_host::realm::Act;
use prism_host::signin::{Account, Pending};
use prism_host::transport::Transport;
use tauri::{Manager as _, RunEvent, WindowEvent};

pub use shell::Shell;

/// What the program runs on: the platform's key store, prompt and lock, the
/// network, what was kept of the account, and whoever does the rest of what
/// the host says.
pub struct Parts {
    pub holder: Arc<dyn Holder>,
    pub watch: Arc<dyn LockWatch>,
    pub presence: Arc<dyn Presence>,
    pub transport: Arc<dyn Transport>,
    pub kept: Kept,
    pub rest: Arc<dyn Rest>,
}

/// What a process before this one kept.
pub struct Kept {
    /// Where the account pages are.
    pub origin: String,
    /// What this device is called.
    pub device: String,
    pub account: Option<Account>,
    /// The key the holder has as the device's own.
    pub known: Option<PublicKey>,
    pub pending: Option<Pending>,
}

/// What of the host's acts is neither a window's, a home's traffic nor a
/// prompt.
pub trait Rest: Send + Sync {
    fn carry(&self, shell: &Shell, act: Act);
}

/// Runs the program until it is quit.
pub fn run(parts: Parts) {
    let app = tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![
            commands::bridge_post,
            commands::bridge_listen,
            commands::system_listen,
            commands::system_verdict,
            commands::system_submit,
            commands::system_answer,
            commands::system_closed,
        ])
        .setup(move |app| {
            let shell = Shell::new(app.handle().clone(), parts);
            app.manage(shell);
            app.state::<Shell>().begin();
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("the program can be started");
    app.run(|app, event| match event {
        // The framework ends a program that has no window. This one has none
        // between one surface and the next, and ends when it is quit.
        RunEvent::ExitRequested { api, .. } if !app.state::<Shell>().is_quit() => {
            api.prevent_exit();
        }
        // By now the window's label is free for the next.
        RunEvent::WindowEvent {
            label,
            event: WindowEvent::Destroyed,
            ..
        } => app.state::<Shell>().destroyed(&label),
        _ => {}
    });
}
