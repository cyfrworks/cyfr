// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who has the keyboard, and so whether the windows' person is here.
//!
//! Each of CYFR's windows says when it has it and when it has it no more, and none
//! says where it went then. So each turn finds first what that comes to by now. On
//! Windows no window says so, and the system is asked there.

use std::sync::Mutex;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use prism_host::commands::{MAIN, SYSTEM};
use prism_host::outside::Now;
use prism_host::realm::{Act, Homes};
use tauri::{AppHandle, Manager as _};

use super::turns::{self, Turn};
use crate::Shell;
use crate::shell::held;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Keyboard {
    /// With another program, or with nobody.
    Elsewhere,
    /// The window of this label has it.
    In(&'static str),
    /// The window of this label had it a moment ago: another says that it has it
    /// now, or that one goes, or its person went to another program.
    Left(&'static str),
    /// CYFR's to take, and no window is there to: one had it as it went, or the
    /// program was started by a press.
    Ours,
    /// CYFR's to take until then, since its person is on their way here.
    Coming(Instant),
}

/// How a window stands that may have it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Place {
    There,
    /// Nobody can be at it: it is in the taskbar or the Dock, or out of sight.
    Away,
    /// It is about to go, and there yet.
    Goes,
    Gone,
}

/// How long a person is on their way. A window that comes before them has the
/// keyboard within a fraction of it.
const COMES: Duration = Duration::from_secs(3);

impl Keyboard {
    /// Its person presses their way here.
    pub(super) fn pressed(self, now: Instant) -> Self {
        match self {
            Self::In(_) | Self::Left(_) => self,
            Self::Elsewhere | Self::Ours | Self::Coming(_) => Self::Coming(now + COMES),
        }
    }

    /// The window of `label` says that it `has` it, or has it no more.
    pub(super) fn told(self, label: &'static str, has: bool) -> Self {
        match self {
            _ if has => Self::In(label),
            Self::In(its) if its == label => Self::Left(label),
            it => it,
        }
    }

    /// What its windows did not say, where a system that is asked says that the one
    /// of `front` has it, or none of them.
    #[cfg(any(windows, test))]
    pub(super) fn missed(
        self,
        front: Option<&'static str>,
    ) -> impl Iterator<Item = (&'static str, bool)> {
        let known = match self {
            Self::In(label) => Some(label),
            _ => None,
        };
        let missed = (known != front).then_some([(known, false), (front, true)]);
        let missed = missed.into_iter().flatten();
        missed.filter_map(|(label, has)| Some((label?, has)))
    }

    /// Who has it `now`, with the windows as `place` has them. One that lost it
    /// `is_left` where nothing says more of that.
    pub(super) fn found(
        self,
        place: impl Fn(&'static str) -> Place,
        is_left: bool,
        now: Instant,
    ) -> Self {
        let is = match self {
            Self::In(label) | Self::Left(label) => match (place(label), self) {
                // It had it as it went, however it went.
                (Place::Gone, _) => Self::Ours,
                // Linux says later than the keyboard that a window is back.
                (Place::Away, Self::In(_)) if cfg!(target_os = "linux") => self,
                (Place::Away, _) => Self::Elsewhere,
                (Place::There, Self::Left(_)) if is_left => Self::Elsewhere,
                (Place::There | Place::Goes, _) => self,
            },
            Self::Elsewhere | Self::Ours | Self::Coming(_) => self,
        };
        match is {
            // A window is there to take it, and says so soon or never.
            Self::Ours if [MAIN, SYSTEM].map(place).contains(&Place::There) => {
                Self::Coming(now + COMES)
            }
            Self::Coming(until) if until <= now => Self::Elsewhere,
            _ => is,
        }
    }

    pub(super) fn is_here(self) -> bool {
        self != Self::Elsewhere
    }

    /// Whether its person is at a window of CYFR's, or was a moment ago.
    pub(super) fn is_at_one(self) -> bool {
        matches!(self, Self::In(_) | Self::Left(_))
    }
}

/// It is the turns' alone to write.
static KEYBOARD: Mutex<Keyboard> = Mutex::new(Keyboard::Ours);

pub(super) fn now() -> Keyboard {
    *held(&KEYBOARD)
}

/// The program was started by nobody's press: its person is elsewhere.
#[cfg(target_os = "linux")]
pub(crate) fn starts_unasked() {
    *held(&KEYBOARD) = Keyboard::Elsewhere;
}

/// Has it be `is` from now, and answers what it was.
pub(super) fn is_now(_: &Turn<'_>, is: impl FnOnce(Keyboard) -> Keyboard) -> Keyboard {
    let mut keyboard = held(&KEYBOARD);
    let was = *keyboard;
    *keyboard = is(was);
    was
}

/// Finds who has it as a turn begins or ends, which is where Windows is asked, that
/// says more of it than the windows do. Whoever was at a window `is_left` where that
/// lost it and nothing says more. The host is told where its person is here no more,
/// and calls them for what waits where they did not come.
pub(super) fn settles(turn: &Turn<'_>, is_left: bool) {
    let app = turn.app();
    #[cfg(windows)]
    super::asks_windows(turn);
    let is_left = is_left && !super::is_in_menu();
    let now = Instant::now();
    // No window is asked while it is held.
    let is = self::now().found(|label| super::place(app, label), is_left, now);
    let was = is_now(turn, |_| is);
    match is {
        _ if is == was => {}
        Keyboard::Elsewhere => {
            super::WAS_HANDED_ON.store(false, Ordering::Release);
            match was {
                Keyboard::Coming(_) => tells(app, Homes::came_not),
                _ => attends(app, false),
            }
        }
        Keyboard::Coming(until) => turns::later(app, until, |_| ()),
        _ => {}
    }
}

/// The wall's tries have windows and no host.
pub(super) fn tells(app: &AppHandle, what: impl FnOnce(&mut Homes, Now) -> Vec<Act>) {
    if let Some(shell) = app.try_state::<Shell>() {
        shell.with(what);
    }
}

/// The host is told whether its person is at a window of CYFR's: of what they have
/// before them it gives no notice, and it counts for how often it called them. So it
/// is told wherever the keyboard comes to be CYFR's, or is so no more.
pub(super) fn attends(app: &AppHandle, is: bool) {
    tells(app, |homes, _| {
        homes.attended(is);
        Vec::new()
    });
}
