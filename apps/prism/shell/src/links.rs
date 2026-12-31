// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The links that bring a person back from the system's browser. Each is the
//! host's to read, and reaches no WebView: none goes by an event of the
//! framework's, which every WebView could hear.
//!
//! The system hands one over as the one argument the program is started with.
//! Where the program runs already, the second start hands its argument to the
//! first and ends. A Mac starts no second program: it tells the one there is.

use std::ffi::OsString;
use std::sync::{Mutex, PoisonError};

use tauri::{AppHandle, Manager as _};

use crate::{Shell, windows};

/// The links that came before the host could be told of them.
pub(crate) struct Early(Mutex<Option<Vec<String>>>);

impl Early {
    /// Before the program has begun, with the link it was started with.
    pub(crate) fn new() -> Self {
        Self(Mutex::new(Some(
            of(std::env::args_os()).into_iter().collect(),
        )))
    }

    /// Keeps `link` for the host to begin with, or hands it back where it has
    /// begun.
    fn keep(&self, link: String) -> Option<String> {
        let mut early = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(links) = early.as_mut() else {
            return Some(link);
        };
        links.push(link);
        None
    }

    /// The host is there, and is told of each from now on.
    pub(crate) fn begin(&self) -> Vec<String> {
        let mut early = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        early.take().unwrap_or_default()
    }
}

/// The one argument in `arguments`, which begin with the program's own name.
fn of(arguments: impl IntoIterator<Item = OsString>) -> Option<String> {
    let mut arguments = arguments.into_iter().skip(1);
    let link = arguments.next()?.into_string().ok()?;
    arguments.next().is_none().then_some(link)
}

/// Has a second start hand its argument to the program that runs, and end
/// before it opens anything of the person's.
#[cfg(not(target_os = "macos"))]
pub(crate) fn one_program() -> tauri::plugin::TauriPlugin<tauri::Wry> {
    tauri_plugin_single_instance::init(|app, arguments, _| {
        came(app, of(arguments.into_iter().map(OsString::from)));
    })
}

/// The system handed over `link`, or started the program again without one.
/// Its person is on their way back here, whatever it says.
///
/// Whoever tells it waits for nothing that is done about it. On Linux that is
/// a thread the answers of the bus come by, and the keyring is asked over the
/// bus. On the others it is the one that draws.
pub(crate) fn came(app: &AppHandle, link: Option<String>) {
    let app = app.clone();
    tauri::async_runtime::spawn_blocking(move || {
        let link = link.and_then(|link| app.state::<Early>().keep(link));
        if let Some(shell) = app.try_state::<Shell>() {
            if let Some(link) = link {
                shell.with(|homes, now| homes.returned(&link, now));
            }
            windows::front(&app);
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_link_is_the_one_argument_there_is() {
        let of = |arguments: &[&str]| of(arguments.iter().map(OsString::from));
        assert_eq!(of(&[]), None);
        assert_eq!(of(&["prism"]), None);
        let link = "run.cyfr.app:/oauth?state=n.a&code=b";
        assert_eq!(of(&["prism", link]).as_deref(), Some(link));
        assert_eq!(of(&["prism", link, "--more"]), None);
    }

    /// The program goes on where an argument is no text.
    #[cfg(unix)]
    #[test]
    fn an_argument_that_is_no_text_is_none() {
        use std::os::unix::ffi::OsStringExt as _;
        assert_eq!(of(["prism".into(), OsString::from_vec(vec![0xff])]), None);
    }

    #[test]
    fn what_came_early_is_told_once_the_host_is_there() {
        let early = Early(Mutex::new(Some(Vec::new())));
        assert_eq!(early.keep("a".to_owned()), None);
        assert_eq!(early.begin(), ["a"]);
        assert_eq!(early.keep("b".to_owned()).as_deref(), Some("b"));
        assert_eq!(early.begin(), Vec::<String>::new());
    }

    /// A Mac hands over what it has read as an address, and that is still the
    /// link.
    #[test]
    fn an_address_that_was_read_is_written_as_it_was() {
        let link = "run.cyfr.app:/oauth?state=n.AAEC-_&code=4%2F0A%25b.c~d";
        assert_eq!(String::from(tauri::Url::parse(link).unwrap()), link);
    }
}
