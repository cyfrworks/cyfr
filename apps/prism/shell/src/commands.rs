// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The eight commands. Each is held to its caller before anything it was
//! called with is read (`prism_host::commands`), whatever the permission
//! tables have already said.
//!
//! They run off the main thread, which makes and destroys the windows.

use prism_host::commands::{self, Caller, Command};
use prism_host::prima::GateRejection;
use prism_host::refusals::Fault;
use tauri::ipc::Channel;
use tauri::{Manager as _, State, Webview};
use zeroize::Zeroizing;

use crate::{Shell, windows};

/// The WebView a call came from. The framework hands a command the instance
/// that made it, and what is asked here is asked of that instance.
struct Calling<'a> {
    webview: &'a Webview,
    shell: &'a Shell,
}

impl Caller for Calling<'_> {
    fn label(&self) -> &str {
        self.webview.label()
    }

    fn generation(&self) -> Option<u64> {
        self.shell.generation_of(self.webview)
    }

    fn url(&self) -> Option<String> {
        self.webview.url().ok().map(String::from)
    }
}

/// The generation of the WebView that calls `command`, once it is the one
/// that may.
fn admitted(command: Command, webview: &Webview, shell: &Shell) -> Result<u64, GateRejection> {
    let caller = Calling { webview, shell };
    commands::admitted(command, &caller, || shell.current(command))
        .ok_or_else(|| Fault::EpochOver.rejection())
}

/// The same of one that is to be given a channel. On Linux it takes until every
/// page's process is shut in, and who called may be gone by then.
fn admitted_to_hear(
    command: Command,
    webview: &Webview,
    shell: &Shell,
) -> Result<u64, GateRejection> {
    #[cfg(target_os = "linux")]
    {
        let is_there = || admitted(command, webview, shell).is_ok();
        admitted(command, webview, shell)?;
        crate::sandbox::admit(webview, is_there).map_err(Fault::rejection)?;
    }
    admitted(command, webview, shell)
}

#[tauri::command(async)]
pub fn bridge_listen(
    webview: Webview,
    shell: State<'_, Shell>,
    channel: Channel,
) -> Result<(), GateRejection> {
    let generation = admitted_to_hear(Command::BridgeListen, &webview, &shell)?;
    shell
        .bridge_listen(generation, channel)
        .map_err(Fault::rejection)
}

#[tauri::command(async)]
pub fn bridge_post(
    webview: Webview,
    shell: State<'_, Shell>,
    message: String,
) -> Result<(), GateRejection> {
    let generation = admitted(Command::BridgePost, &webview, &shell)?;
    shell
        .bridge_post(generation, &message)
        .map_err(Fault::rejection)
}

#[tauri::command(async)]
pub fn system_listen(
    webview: Webview,
    shell: State<'_, Shell>,
    channel: Channel,
) -> Result<(), GateRejection> {
    let instance = admitted_to_hear(Command::SystemListen, &webview, &shell)?;
    shell.system_listen(instance, channel);
    Ok(())
}

/// What the document says is dropped where it is nothing it may say: it is
/// told nothing of that.
fn respond(
    command: Command,
    webview: &Webview,
    shell: &Shell,
    message: String,
) -> Result<(), GateRejection> {
    let message = Zeroizing::new(message);
    let instance = admitted(command, webview, shell)?;
    prism_platform::trace(&format!("hears {instance}: {} {}", command.name(), message.split("\"t\":\"").nth(1).and_then(|it| it.split('"').next()).unwrap_or("?")));
    windows::asks_who_is_in_front(webview.app_handle());
    shell.with(|homes, now| homes.system_respond(instance, command, message, now));
    Ok(())
}

#[tauri::command(async)]
pub fn system_verdict(
    webview: Webview,
    shell: State<'_, Shell>,
    message: String,
) -> Result<(), GateRejection> {
    respond(Command::SystemVerdict, &webview, &shell, message)
}

#[tauri::command(async)]
pub fn system_submit(
    webview: Webview,
    shell: State<'_, Shell>,
    message: String,
) -> Result<(), GateRejection> {
    respond(Command::SystemSubmit, &webview, &shell, message)
}

#[tauri::command(async)]
pub fn system_answer(
    webview: Webview,
    shell: State<'_, Shell>,
    message: String,
) -> Result<(), GateRejection> {
    respond(Command::SystemAnswer, &webview, &shell, message)
}

#[tauri::command(async)]
pub fn system_closed(
    webview: Webview,
    shell: State<'_, Shell>,
    message: String,
) -> Result<(), GateRejection> {
    respond(Command::SystemClosed, &webview, &shell, message)
}

#[tauri::command(async)]
pub fn system_call(
    webview: Webview,
    shell: State<'_, Shell>,
    message: String,
) -> Result<(), GateRejection> {
    respond(Command::SystemCall, &webview, &shell, message)
}
