// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The links that bring a person back from the system's browser. Each is the
//! host's to read, and reaches no WebView: none goes by an event of the
//! framework's, which every WebView could hear.
//!
//! The system hands one over as the one argument the program is started with.
//! Where the program runs already, the second start hands its argument to the
//! first and ends. A Mac starts no second program: it tells the one there is.
//!
//! On Windows a press on one of the app's notices comes by such a link too.

use std::ffi::OsString;
use std::sync::{Mutex, PoisonError};

use prism_host::outside::Now;
use prism_host::realm::{Act, Homes};
use tauri::{AppHandle, Manager as _};

use crate::windows::By;
use crate::{Shell, windows};

/// The links that came before the host could be told of them.
pub(crate) struct Early(Mutex<Option<Vec<String>>>);

impl Early {
    /// Before the program has begun, with the link it was started with.
    pub(crate) fn new() -> Self {
        Self(Mutex::new(Some(
            Start::of(std::env::args_os()).link.into_iter().collect(),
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

    /// Keeps `link`, or has `then` done with it where the host has begun.
    ///
    /// Whoever tells of a link waits for nothing that is done about it. On
    /// Linux that is a thread the answers of the bus come by, and the keyring
    /// is asked over the bus. On the others it is the one that draws.
    fn tells(&self, link: Option<String>, then: impl FnOnce(Option<String>) + Send + 'static) {
        let link = link.and_then(|link| self.keep(link));
        tauri::async_runtime::spawn_blocking(move || then(link));
    }

    /// The host is there, and is told of each from now on.
    pub(crate) fn begin(&self) -> Vec<String> {
        let mut early = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        early.take().unwrap_or_default()
    }
}

/// What a start of the program was given.
struct Start {
    /// The one argument, beside a press.
    link: Option<String>,
    /// What lets a window come to the front, where an argument has to carry
    /// it: on Linux (`crate::press`).
    #[cfg(not(target_os = "macos"))]
    press: Option<String>,
}

impl Start {
    /// The start by `arguments`, which begin with the program's own name.
    fn of(arguments: impl IntoIterator<Item = OsString>) -> Self {
        let arguments: Vec<OsString> = arguments.into_iter().skip(1).collect();
        #[cfg(target_os = "linux")]
        let (arguments, press) = crate::press::apart(arguments);
        let one = <[OsString; 1]>::try_from(arguments).ok();
        let link = one.and_then(|[link]| link.into_string().ok());
        Self {
            link,
            #[cfg(target_os = "linux")]
            press,
            #[cfg(windows)]
            press: None,
        }
    }
}

/// Has a second start hand its argument to the program that runs, and end
/// before it opens anything of the person's.
#[cfg(not(target_os = "macos"))]
pub(crate) fn one_program() -> tauri::plugin::TauriPlugin<tauri::Wry> {
    tauri_plugin_single_instance::init(|app, arguments, _| {
        let start = Start::of(arguments.into_iter().map(OsString::from));
        came(app, start.link, start.press);
    })
}

/// The system handed over `link`, or started the program again without one.
/// Its person is on their way back here by a press, and is met there before
/// anything is done about it. What no press is behind stays where it is.
pub(crate) fn came(app: &AppHandle, link: Option<String>, press: Option<String>) {
    #[cfg(windows)]
    if link
        .as_deref()
        .is_some_and(|it| crate::notice::is_pressed(app, it))
    {
        return;
    }
    let told = app.clone();
    let is_start = link.is_none();
    app.state::<Early>().tells(link, move |link| {
        let Some(shell) = told.try_state::<Shell>() else {
            return;
        };
        // A page may open any link. One that nobody here waits for has no window
        // come back that is closed.
        let is_theirs = link.as_deref().map_or(is_start, |link| shell.awaits(link));
        let is_pressed = windows::is_pressed(press.as_deref());
        let given = press.clone();
        let then = |homes: &mut Homes, now| {
            let mut acts = Vec::new();
            if is_start && gives_way(homes, given, is_pressed, now, &mut acts) {
                return (false, acts);
            }
            if is_theirs {
                acts.extend(homes.reopens(now));
            }
            if let Some(link) = link {
                acts.extend(homes.returned(&link, now));
            }
            (true, acts)
        };
        let by = By::Desktop(press);
        // Whoever starts the app again means it, and so does whoever comes back
        // from where it sent them.
        if is_theirs && is_pressed {
            shell.pressed(by, then);
            return;
        }
        let comes = is_theirs || !windows::is_closed();
        shell.with(|homes, now| then(homes, now).1);
        if comes && is_pressed {
            shell.after(|turn| windows::brings(turn, by));
        } else if comes {
            shell.after(windows::calls_back);
        }
    });
}

/// By a start they mean the newer app that lies in this one's place, where one does:
/// answers whether that is begun by it, with the `press`. Else what comes of it is
/// asked of them first. What a link is of is known to this one alone.
fn gives_way(
    homes: &mut Homes,
    press: Option<String>,
    is_pressed: bool,
    now: Now,
    acts: &mut Vec<Act>,
) -> bool {
    #[cfg(target_os = "linux")]
    if crate::replaced::is() {
        acts.extend(homes.gives_way(is_pressed, now));
        if acts.iter().any(|it| matches!(it, Act::GiveWay)) {
            crate::replaced::pressed(press);
            return true;
        }
    }
    #[cfg(not(target_os = "linux"))]
    let _ = (homes, press, is_pressed, now, acts);
    false
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use prism_host::links::SCHEME;

    use super::*;

    #[test]
    fn a_link_is_the_one_argument_there_is() {
        let of = |arguments: &[&str]| Start::of(arguments.iter().map(OsString::from)).link;
        assert_eq!(of(&[]), None);
        assert_eq!(of(&["prism"]), None);
        let link = &*format!("{SCHEME}:/oauth?state=n.a&code=b");
        assert_eq!(of(&["prism", link]).as_deref(), Some(link));
        assert_eq!(of(&["prism", link, "--more"]), None);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_press_stands_beside_a_link_or_alone() {
        let of = |arguments: &[&str]| {
            let start = Start::of(arguments.iter().map(OsString::from));
            (start.link, start.press)
        };
        let text = |it: &str| Some(it.to_owned());
        let link = &*format!("{SCHEME}:/account/none?attempt=a");
        assert_eq!(of(&["prism", link, "--press=a"]), (text(link), text("a")));
        assert_eq!(of(&["prism", "--press=a"]), (None, text("a")));
        assert_eq!(of(&["prism", link]), (text(link), None));
        assert_eq!(of(&["prism", link, link, "--press=a"]), (None, text("a")));
    }

    /// The program goes on where an argument is no text.
    #[cfg(unix)]
    #[test]
    fn an_argument_that_is_no_text_is_none() {
        use std::os::unix::ffi::OsStringExt as _;
        let start = Start::of(["prism".into(), OsString::from_vec(vec![0xff])]);
        assert_eq!(start.link, None);
    }

    #[test]
    fn what_came_early_is_told_once_the_host_is_there() {
        let early = Early(Mutex::new(Some(Vec::new())));
        assert_eq!(early.keep("a".to_owned()), None);
        assert_eq!(early.begin(), ["a"]);
        assert_eq!(early.keep("b".to_owned()).as_deref(), Some("b"));
        assert_eq!(early.begin(), Vec::<String>::new());
    }

    /// What is done about a link may ask the keyring, whose answer comes by the
    /// very thread that told of the link.
    #[test]
    fn whoever_tells_of_a_link_waits_for_nothing() {
        let early = Early(Mutex::new(None));
        let (answers, answer) = std::sync::mpsc::channel();
        let (ends, end) = std::sync::mpsc::channel();
        early.tells(Some("a".to_owned()), move |link| {
            let answered = answer.recv_timeout(Duration::from_secs(5)).is_ok();
            ends.send((link, answered)).unwrap();
        });
        answers.send(()).unwrap();
        assert_eq!(end.recv(), Ok((Some("a".to_owned()), true)));
    }

    /// One that comes before the host is kept by the time that is told.
    #[test]
    fn an_early_link_is_there_as_the_host_begins() {
        let early = Early(Mutex::new(Some(Vec::new())));
        early.tells(Some("a".to_owned()), |_| {});
        assert_eq!(early.begin(), ["a"]);
    }

    /// A Mac hands over what it has read as an address, and that is still the
    /// link.
    #[test]
    fn an_address_that_was_read_is_written_as_it_was() {
        let link = format!("{SCHEME}:/oauth?state=n.AAEC-_&code=4%2F0A%25b.c~d");
        assert_eq!(String::from(tauri::Url::parse(&link).unwrap()), link);
    }
}
