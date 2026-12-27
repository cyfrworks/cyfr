// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The seven commands. Each is held to its caller before anything it was
//! called with is read (`prism_host::commands`), whatever the permission
//! tables have already said.
//!
//! They run off the main thread, which makes and destroys the windows.

use prima::GateRejection;
use prism_host::commands::{Caller, Command, admits};
use prism_host::refusals::Fault;
use tauri::ipc::Channel;
use tauri::{State, Webview};
use zeroize::Zeroizing;

use crate::Shell;

/// The generation of the WebView that calls `command`, once it is the one
/// that may.
fn admitted(command: Command, webview: &Webview, shell: &Shell) -> Result<u64, GateRejection> {
    let refused = || Fault::EpochOver.rejection();
    let url = webview.url().map_err(|_| refused())?;
    let caller = Caller {
        label: webview.label(),
        generation: shell.made(webview.label()).ok_or_else(refused)?,
        url: url.as_str(),
    };
    if admits(command, &caller, shell.current(command)) {
        Ok(caller.generation)
    } else {
        Err(refused())
    }
}

#[tauri::command(async)]
pub fn bridge_listen(
    webview: Webview,
    shell: State<'_, Shell>,
    channel: Channel,
) -> Result<(), GateRejection> {
    let generation = admitted(Command::BridgeListen, &webview, &shell)?;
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
    let instance = admitted(Command::SystemListen, &webview, &shell)?;
    shell.system_listen(instance, channel);
    Ok(())
}

/// A response is dropped where it is none: its document is told nothing.
fn respond(
    command: Command,
    webview: &Webview,
    shell: &Shell,
    message: String,
) -> Result<(), GateRejection> {
    let message = Zeroizing::new(message);
    let instance = admitted(command, webview, shell)?;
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
