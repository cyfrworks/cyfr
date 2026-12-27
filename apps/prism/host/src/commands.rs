// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The native command boundary: the seven commands the shell declares, and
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
}

impl Command {
    pub const ALL: [Self; 7] = [
        Self::BridgePost,
        Self::BridgeListen,
        Self::SystemListen,
        Self::SystemVerdict,
        Self::SystemSubmit,
        Self::SystemAnswer,
        Self::SystemClosed,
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
            | Self::SystemClosed => SYSTEM,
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

/// Who calls, as the shell finds it out from the framework and from its own
/// record, and never from what is called with.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Caller<'a> {
    pub label: &'a str,
    /// The generation the shell made this WebView under.
    pub generation: u64,
    /// The address of the document that is in it now.
    pub url: &'a str,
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

/// Whether `caller` may call `command`, where `current` is the generation of
/// the WebView the host made last under that label.
pub fn admits(command: Command, caller: &Caller<'_>, current: Option<u64>) -> bool {
    caller.label == command.webview()
        && current == Some(caller.generation)
        && is_embedded(caller.label, caller.url)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_command_is_its_own_webviews() {
        for command in Command::ALL {
            let label = command.webview();
            let document = document_of(label).unwrap();
            let url = format!("tauri://localhost/{document}");
            let caller = Caller {
                label,
                generation: 3,
                url: &url,
            };
            assert!(admits(command, &caller, Some(3)), "{command:?}");
            let windows = format!("http://tauri.localhost/{document}?a#b");
            assert!(admits(
                command,
                &Caller {
                    url: &windows,
                    ..caller
                },
                Some(3)
            ));
            // Another generation, or none there is.
            assert!(!admits(command, &caller, Some(4)));
            assert!(!admits(command, &caller, None));
            let other = if label == MAIN { SYSTEM } else { MAIN };
            let theirs = format!("tauri://localhost/{}", document_of(other).unwrap());
            for caller in [
                Caller {
                    label: other,
                    ..caller
                },
                Caller {
                    label: other,
                    url: &theirs,
                    ..caller
                },
                Caller {
                    label: "",
                    ..caller
                },
                Caller {
                    url: &theirs,
                    ..caller
                },
                Caller {
                    url: "tauri://localhost/",
                    ..caller
                },
                Caller {
                    url: "https://evil.example/app.html",
                    ..caller
                },
                Caller {
                    url: "http://tauri.localhost.evil.example/app.html",
                    ..caller
                },
                Caller {
                    url: "tauri://localhost.evil/system.html",
                    ..caller
                },
                Caller {
                    url: "about:blank",
                    ..caller
                },
            ] {
                assert!(!admits(command, &caller, Some(3)), "{command:?} {caller:?}");
            }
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
    fn seven_commands_and_no_other() {
        let names = Command::ALL.map(Command::name);
        let of = |label: &str| {
            Command::ALL
                .iter()
                .filter(|it| it.webview() == label)
                .count()
        };
        assert_eq!((of(MAIN), of(SYSTEM)), (2, 5));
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
