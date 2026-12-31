// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The native command boundary: the eight commands the shell declares, and
//! what each requires of whoever calls it.
//!
//! The permission tables of the packaged program are one wall. This is the
//! other: a command is the one WebView's it is declared for, called by the
//! instance the host made last, from the document embedded in the program.

/// The WebView of the application, and the one of the system document.
pub const MAIN: &str = "main";
pub const SYSTEM: &str = "system";

/// Where each platform's WebView has the program's own documents.
const ORIGINS: [&str; 2] = ["tauri://localhost", "http://tauri.localhost"];

/// Every command an application of this program can be granted, and no
/// other. Widening it is a stated decision (SECURITY.md).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Command {
    BridgePost,
    BridgeListen,
    SystemListen,
    SystemVerdict,
    SystemSubmit,
    SystemAnswer,
    SystemClosed,
    SystemCall,
}

impl Command {
    pub const ALL: [Self; 8] = [
        Self::BridgePost,
        Self::BridgeListen,
        Self::SystemListen,
        Self::SystemVerdict,
        Self::SystemSubmit,
        Self::SystemAnswer,
        Self::SystemClosed,
        Self::SystemCall,
    ];

    pub const fn name(self) -> &'static str {
        match self {
            Self::BridgePost => "bridge_post",
            Self::BridgeListen => "bridge_listen",
            Self::SystemListen => "system_listen",
            Self::SystemVerdict => "system_verdict",
            Self::SystemSubmit => "system_submit",
            Self::SystemAnswer => "system_answer",
            Self::SystemClosed => "system_closed",
            Self::SystemCall => "system_call",
        }
    }

    /// The label of the one WebView that may call it.
    pub const fn webview(self) -> &'static str {
        match self {
            Self::BridgePost | Self::BridgeListen => MAIN,
            Self::SystemListen
            | Self::SystemVerdict
            | Self::SystemSubmit
            | Self::SystemAnswer
            | Self::SystemClosed
            | Self::SystemCall => SYSTEM,
        }
    }
}

/// What carries a channel's larger payloads to its WebView: one command of
/// the framework's own, which it dispatches outside the permission tables.
/// It is no command of the application's, no capability grants it, and it is
/// the one of exactly this version of the framework.
pub const TRANSPORT: Transport = Transport {
    tauri: "2.13.1",
    command: "plugin:__TAURI_CHANNEL__|fetch",
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Transport {
    pub tauri: &'static str,
    pub command: &'static str,
}

/// The commands a program's `source` registers, in their order, or none
/// where it does not register them in one place.
pub fn handlers_of(source: &str) -> Option<Vec<&str>> {
    let mut places = source.split("generate_handler![").skip(1);
    let (Some(place), None) = (places.next(), places.next()) else {
        return None;
    };
    let (listed, _) = place.split_once(']')?;
    let named = listed.split(',').map(str::trim).filter(|it| !it.is_empty());
    Some(
        named
            .map(|it| it.rsplit("::").next().unwrap_or(it))
            .collect(),
    )
}

/// The file each WebView is made with, and never leaves.
pub fn document_of(webview: &str) -> Option<&'static str> {
    match webview {
        MAIN => Some("app.html"),
        SYSTEM => Some("system.html"),
        _ => None,
    }
}

/// The one WebView a call came from, as the framework has it: this very
/// instance, and not whichever has its label now.
pub trait Caller {
    fn label(&self) -> &str;
    /// The generation this instance was made under, kept with the instance.
    fn generation(&self) -> Option<u64>;
    /// The address of the document that is in it now. Asking may take long:
    /// the framework answers from its main thread.
    fn url(&self) -> Option<String>;
}

/// Whether `url` is the document `webview` is made with.
pub fn is_embedded(webview: &str, url: &str) -> bool {
    let address = url.split(['?', '#']).next().unwrap_or(url);
    document_of(webview).is_some_and(|document| {
        ORIGINS.iter().any(|origin| {
            let path = address
                .strip_prefix(origin)
                .and_then(|it| it.strip_prefix('/'));
            path == Some(document)
        })
    })
}

/// The generation of `caller`, once it may call `command`. `current` says
/// which generation the host has under that label, and is asked last.
///
/// What is answered is the caller's own, whatever has been made and
/// destroyed since it called. The host holds each command to it once more as
/// it carries it out, so a call that waited is never the next one's.
pub fn admitted(
    command: Command,
    caller: &dyn Caller,
    current: impl FnOnce() -> Option<u64>,
) -> Option<u64> {
    let generation = caller.generation()?;
    let is_its = caller.label() == command.webview()
        && is_embedded(caller.label(), &caller.url()?)
        && current() == Some(generation);
    is_its.then_some(generation)
}

/// Run in every frame before anything of a document's: what a page has no name
/// for. An engine that leaves peer connections out of the content policy has
/// none to make here. And no script has the system draw anything, which would
/// stand outside the document's own surface and could ask a person for what
/// only the host may. Each dialog of a page's own answers at once as one that
/// was dismissed, and the editor's command that prints does nothing. What picks
/// files, a day, a colour, a screen, a device, a passkey, or a program to share
/// with is not there; nor is what its person copied, the page as the whole
/// screen, a picture that floats over every window, or a pointer that is kept
/// from its person.
///
/// The engine's own menu comes only where one types and on what is selected, to
/// cut, copy and paste. Elsewhere it would offer to go back or to load the page
/// anew, which are no steps of the app's.
///
/// WebKit does not run it in the empty document that stands in a frame until
/// the frame's own has come, or for good where the policy keeps that out. So
/// there each of these is the engine's to refuse too (prism.md §5.3).
pub const DOCUMENT_START: &str = r#"for (const [of, name, value] of [
  [globalThis, "RTCPeerConnection", undefined],
  [globalThis, "webkitRTCPeerConnection", undefined],
  [globalThis, "alert", () => undefined],
  [globalThis, "confirm", () => false],
  [globalThis, "prompt", () => null],
  [globalThis, "print", () => undefined],
  [Document.prototype, "execCommand", () => false],
  [globalThis, "EyeDropper", undefined],
  [globalThis, "PresentationRequest", undefined],
  [globalThis, "documentPictureInPicture", undefined],
  [globalThis, "showDirectoryPicker", undefined],
  [globalThis, "showOpenFilePicker", undefined],
  [globalThis, "showSaveFilePicker", undefined],
  [HTMLInputElement.prototype, "showPicker", undefined],
  [HTMLSelectElement.prototype, "showPicker", undefined],
  [Element.prototype, "requestFullscreen", undefined],
  [Element.prototype, "requestPointerLock", undefined],
  [Element.prototype, "webkitRequestFullScreen", undefined],
  [Element.prototype, "webkitRequestFullscreen", undefined],
  [HTMLMediaElement.prototype, "remote", undefined],
  [HTMLMediaElement.prototype, "webkitShowPlaybackTargetPicker", undefined],
  [HTMLVideoElement.prototype, "requestPictureInPicture", undefined],
  [HTMLVideoElement.prototype, "webkitEnterFullScreen", undefined],
  [HTMLVideoElement.prototype, "webkitEnterFullscreen", undefined],
  [HTMLVideoElement.prototype, "webkitSetPresentationMode", undefined],
  [Navigator.prototype, "bluetooth", undefined],
  [Navigator.prototype, "clipboard", undefined],
  [Navigator.prototype, "credentials", undefined],
  [Navigator.prototype, "hid", undefined],
  [Navigator.prototype, "mediaDevices", undefined],
  [Navigator.prototype, "serial", undefined],
  [Navigator.prototype, "share", undefined],
  [Navigator.prototype, "usb", undefined],
]) {
  Object.defineProperty(of, name, { value, writable: false, configurable: false });
}
addEventListener("contextmenu", (event) => {
  const [at] = event.composedPath();
  const types = "textarea, input:not([type=button], [type=checkbox], [type=color], [type=file], [type=radio], [type=range], [type=submit])";
  const selected = getSelection()?.rangeCount ? [...getSelection().getRangeAt(0).getClientRects()] : [];
  const isOn = ({ left, right, top, bottom }) => left <= event.clientX && event.clientX <= right && top <= event.clientY && event.clientY <= bottom;
  if (!at.isContentEditable && !at.matches?.(types) && !selected.some(isOn)) event.preventDefault();
}, true);"#;

#[cfg(test)]
mod tests {
    use super::*;

    /// A WebView whose address takes `takes` to be read.
    struct Instance<'a> {
        label: &'a str,
        generation: Option<u64>,
        url: &'a str,
        takes: &'a dyn Fn(),
    }

    impl Caller for Instance<'_> {
        fn label(&self) -> &str {
            self.label
        }

        fn generation(&self) -> Option<u64> {
            self.generation
        }

        fn url(&self) -> Option<String> {
            (self.takes)();
            Some(self.url.to_owned())
        }
    }

    #[test]
    fn a_command_is_its_own_webviews() {
        for command in Command::ALL {
            let label = command.webview();
            let document = document_of(label).unwrap();
            let url = format!("tauri://localhost/{document}");
            let admits = |label: &str, generation: Option<u64>, url: &str, current: Option<u64>| {
                let takes = &|| ();
                let caller = Instance {
                    label,
                    generation,
                    url,
                    takes,
                };
                admitted(command, &caller, || current)
            };
            let (own, now) = (Some(3), Some(3));
            assert_eq!(admits(label, own, &url, now), Some(3), "{command:?}");
            let windows = format!("http://tauri.localhost/{document}?a#b");
            assert_eq!(admits(label, own, &windows, now), Some(3));
            // Another generation, or none there is, or none it was made by.
            for (own, now) in [
                (Some(3), Some(4)),
                (Some(3), None),
                (None, Some(3)),
                (None, None),
            ] {
                assert_eq!(admits(label, own, &url, now), None, "{command:?}");
            }
            let other = if label == MAIN { SYSTEM } else { MAIN };
            let theirs = format!("tauri://localhost/{}", document_of(other).unwrap());
            for (label, url) in [
                (other, &*url),
                (other, &theirs),
                ("", &url),
                (label, &theirs),
                (label, "tauri://localhost/"),
                (label, "https://evil.example/app.html"),
                (label, "http://tauri.localhost.evil.example/app.html"),
                (label, "tauri://localhost.evil/system.html"),
                (label, "about:blank"),
            ] {
                assert_eq!(
                    admits(label, own, url, now),
                    None,
                    "{command:?} {label} {url}"
                );
            }
        }
    }

    /// The call of one generation, held up at every point until the next has
    /// been made under its label, is never the next one's.
    #[test]
    fn a_call_that_waits_out_its_webview_is_not_the_next_ones() {
        use std::cell::Cell;
        for command in Command::ALL {
            let label = command.webview();
            let url = format!("tauri://localhost/{}", document_of(label).unwrap());
            let current = Cell::new(Some(1));
            // What is destroyed and made while the address is waited for.
            let steps: [&dyn Fn(); 3] = [&|| current.set(Some(2)), &|| current.set(None), &|| {
                current.set(None);
                current.set(Some(2));
            }];
            for takes in steps {
                current.set(Some(1));
                let stalled = Instance {
                    label,
                    generation: Some(1),
                    url: &url,
                    takes,
                };
                assert_eq!(
                    admitted(command, &stalled, || current.get()),
                    None,
                    "{command:?}"
                );
            }
            // And one held up after that is admitted as its own generation,
            // which is what the host refuses it by (`realm`, `system`).
            current.set(Some(1));
            let caller = Instance {
                label,
                generation: Some(1),
                url: &url,
                takes: &|| (),
            };
            let taken = admitted(command, &caller, || current.replace(Some(2)));
            assert_eq!(taken, Some(1));
        }
    }

    #[test]
    fn what_a_program_registers_is_read_in_one_place() {
        let once = "x.invoke_handler(generate_handler![a::b_c, d,\n])";
        assert_eq!(handlers_of(once), Some(vec!["b_c", "d"]));
        for source in ["", "generate_handler![a", &once.repeat(2)] {
            assert_eq!(handlers_of(source), None, "{source}");
        }
    }

    #[test]
    fn eight_commands_and_no_other() {
        let names = Command::ALL.map(Command::name);
        let of = |label: &str| {
            Command::ALL
                .iter()
                .filter(|it| it.webview() == label)
                .count()
        };
        assert_eq!((of(MAIN), of(SYSTEM)), (2, 6));
        let mut once = names.to_vec();
        once.sort_unstable();
        once.dedup();
        assert_eq!(once.len(), names.len());
        assert!(
            names
                .iter()
                .all(|name| name.starts_with("bridge_") || name.starts_with("system_"))
        );
    }
}
