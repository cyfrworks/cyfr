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

use prism_host::keys::{Holder, Presence};
use prism_host::lock::LockWatch;
use prism_host::realm::Act;
use prism_host::transport::Transport;
use tauri::Manager as _;

pub use shell::Shell;

/// What the program runs on: the platform's key store, prompt and lock, the
/// network, and whoever does the rest of what the host says.
pub struct Parts {
    pub holder: Arc<dyn Holder>,
    pub watch: Arc<dyn LockWatch>,
    pub presence: Arc<dyn Presence>,
    pub transport: Arc<dyn Transport>,
    pub rest: Arc<dyn Rest>,
}

/// What of the host's acts is neither a window's, a home's traffic nor a
/// prompt.
pub trait Rest: Send + Sync {
    /// The program has started: the account and its homes are its to open.
    fn begin(&self, shell: &Shell);
    fn carry(&self, shell: &Shell, act: Act);
}

/// Runs the program until it is quit.
pub fn run(parts: Parts) {
    tauri::Builder::default()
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
        .run(tauri::generate_context!())
        .expect("the program's windows can be made");
}
