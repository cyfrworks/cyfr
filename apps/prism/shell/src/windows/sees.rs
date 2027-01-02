// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who comes, and what is theirs to see: the one rule by which either window is
//! shown, brought back, kept out of sight, or calls.
//!
//! - **What its person's own press leads to is shown at once, with the application
//!   brought back**: as they quit or close a window, open the app by its picture,
//!   the Dock, a menu, a start or a notice, or come back by a link that it waits
//!   for. Whether the desktop handed that press on makes no difference. So nothing
//!   counts as said to them that they have not had before them.
//! - **What comes by itself takes nothing from them.** What is asked waits out of
//!   sight behind the application's window, however that stands, and calls for them
//!   each time anew. A window that is there already stays as it is.
//!
//! What is asked may be a card, what is not sent, or that CYFR keeps running: the
//! rule is the same for each.

/// How the application's window stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum App {
    Open,
    /// It is in the taskbar or the Dock alone.
    PutAway,
    /// Its person closed it, and the app goes on.
    Closed,
    /// There is none.
    Gone,
}

/// What CYFR asks or says in the window of its own.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Asks {
    Nothing,
    /// It is not seen yet: its window is about to be made, or waits.
    New,
    /// Its window was there before.
    Seen,
}

/// What happened.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Came {
    /// Its person pressed for it, wherever that was.
    Pressed,
    /// Something is asked by itself.
    Asked,
    /// The application's window comes by itself: a home answered late, nothing
    /// shows any more that the app runs, or it was started by nobody's press.
    Back,
}

#[derive(Debug, Clone, Copy)]
pub(super) struct Happens {
    pub(super) app: App,
    pub(super) asks: Asks,
    pub(super) came: Came,
    /// Whether the keyboard is CYFR's, by which its person is here.
    pub(super) is_here: bool,
    /// Whether a window has the front as it is shown, whatever it asks for.
    pub(super) has_front: bool,
}

/// How a window is to stand.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Stands {
    /// As it does.
    AsItIs,
    /// Before its person, from wherever it was.
    Shown,
    /// Seen, without the keyboard and the front.
    Behind,
    /// In the taskbar or the Dock alone.
    PutAway,
    /// Out of sight, until they come.
    Unseen,
}

/// Which of the two has the front.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Front {
    App,
    Asks,
}

/// By what its person is called for, beside a notice.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Calls {
    /// The title of the application's window, and its button in the taskbar or its
    /// picture in the Dock.
    Window,
    /// The app's picture in the panel, beside the clock or in the Dock.
    Picture,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Sees {
    pub(super) app: Stands,
    pub(super) asks: Stands,
    /// None takes it from whoever has it.
    pub(super) front: Option<Front>,
    pub(super) calls: Option<Calls>,
}

pub(super) fn sees(happens: Happens) -> Sees {
    let Happens {
        app, asks, came, ..
    } = happens;
    // It brings nothing by itself. They are here by a press that brings the
    // application, and it comes with that.
    if came == Came::Asked && happens.is_here && matches!(app, App::PutAway | App::Closed) {
        return Sees {
            app: Stands::AsItIs,
            asks: match asks {
                Asks::New => Stands::Unseen,
                Asks::Nothing | Asks::Seen => Stands::AsItIs,
            },
            front: None,
            calls: None,
        };
    }
    if happens.is_here || came == Came::Pressed {
        let is_app = app != App::Gone || came == Came::Back;
        let is_asked = asks != Asks::Nothing;
        let shown = |is: bool| if is { Stands::Shown } else { Stands::AsItIs };
        return Sees {
            app: shown(is_app),
            asks: shown(is_asked),
            front: match is_asked {
                true => Some(Front::Asks),
                false => is_app.then_some(Front::App),
            },
            calls: None,
        };
    }
    // Nothing is there that it could wait behind.
    let alone = match happens.has_front {
        true => Stands::PutAway,
        false => Stands::Behind,
    };
    let mut sees = Sees {
        app: Stands::AsItIs,
        asks: Stands::AsItIs,
        front: None,
        calls: Some(match app {
            App::Closed if came == Came::Asked => Calls::Picture,
            _ => Calls::Window,
        }),
    };
    match (came, app, asks) {
        // One that is put away is where it was, and so is one that stands for it.
        (Came::Back, App::PutAway, _) => (sees.app, sees.calls) = (Stands::PutAway, None),
        (Came::Back, App::Closed | App::Gone, _) => sees.app = alone,
        (Came::Asked, App::Gone, Asks::New) => sees.asks = alone,
        (Came::Asked, _, Asks::New) => sees.asks = Stands::Unseen,
        _ => {}
    }
    sees
}

#[cfg(test)]
mod tests {
    use super::*;

    const APPS: [App; 4] = [App::Open, App::PutAway, App::Closed, App::Gone];
    const ASKS: [Asks; 3] = [Asks::Nothing, Asks::New, Asks::Seen];
    const CAME: [Came; 3] = [Came::Pressed, Came::Asked, Came::Back];

    /// Every row there is.
    fn rows() -> impl Iterator<Item = (Happens, Sees)> {
        let apps = APPS.into_iter();
        let both = apps.flat_map(|app| ASKS.map(|asks| (app, asks)));
        let came = both.flat_map(|(app, asks)| CAME.map(|came| (app, asks, came)));
        let all = came.flat_map(|(app, asks, came)| {
            [(false, false), (false, true), (true, false), (true, true)].map(
                |(is_here, has_front)| Happens {
                    app,
                    asks,
                    came,
                    is_here,
                    has_front,
                },
            )
        });
        all.map(|happens| (happens, sees(happens)))
    }

    #[test]
    fn what_their_own_press_leads_to_is_before_them_at_once() {
        let theirs = |it: &Happens| match it.came {
            Came::Pressed => true,
            Came::Asked => it.is_here && !is_on_its_way(it),
            Came::Back => it.is_here,
        };
        let mut seen = 0;
        for (happens, sees) in rows().filter(|(it, _)| theirs(it)) {
            if happens.asks != Asks::Nothing {
                let (asks, front) = (Stands::Shown, Some(Front::Asks));
                assert_eq!((sees.asks, sees.front), (asks, front), "{happens:?}");
            }
            if happens.app != App::Gone {
                assert_eq!(sees.app, Stands::Shown, "{happens:?}");
                assert!(sees.front.is_some(), "{happens:?}");
            }
            assert_eq!(sees.calls, None, "{happens:?}");
            seen += 1;
        }
        assert_eq!(seen, 84);
    }

    /// The application is, by a press of theirs that brings it.
    fn is_on_its_way(it: &Happens) -> bool {
        it.is_here && matches!(it.app, App::PutAway | App::Closed)
    }

    #[test]
    fn what_is_asked_meanwhile_comes_with_the_application() {
        let waits = |it: &Happens| it.came == Came::Asked && is_on_its_way(it);
        let mut seen = 0;
        for (happens, sees) in rows().filter(|(it, _)| waits(it)) {
            assert_eq!((sees.app, sees.front), (Stands::AsItIs, None));
            assert_eq!(sees.calls, None, "they come: {happens:?}");
            let is_new = happens.asks == Asks::New;
            assert_eq!(sees.asks == Stands::Unseen, is_new, "{happens:?}");
            seen += 1;
        }
        assert_eq!(seen, 12);
    }

    #[test]
    fn what_comes_by_itself_takes_nothing_from_them_and_calls() {
        let by_itself = |it: &Happens| it.came != Came::Pressed && !it.is_here;
        let mut seen = 0;
        for (happens, sees) in rows().filter(|(it, _)| by_itself(it)) {
            assert_eq!(sees.front, None, "{happens:?}");
            let both = [sees.app, sees.asks];
            assert!(!both.contains(&Stands::Shown), "{happens:?}");
            // Nothing takes the front by being shown.
            if happens.has_front {
                assert!(!both.contains(&Stands::Behind), "{happens:?}");
            }
            // What is asked waits with the application, and is heard of whether or
            // not its window was there.
            if happens.came == Came::Asked {
                assert!(sees.calls.is_some(), "{happens:?}");
                assert_eq!(sees.app, Stands::AsItIs, "{happens:?}");
                if happens.asks == Asks::New && happens.app != App::Gone {
                    assert_eq!(sees.asks, Stands::Unseen, "{happens:?}");
                }
            }
            seen += 1;
        }
        assert_eq!(seen, 48);
    }

    /// What a person meets, by its name.
    #[test]
    fn who_comes_sees_what_is_theirs() {
        use App::{Closed, Gone, Open, PutAway};
        use Asks::{New, Nothing, Seen};
        use Came::{Asked, Back, Pressed};
        use Stands::{AsItIs, Behind, Shown, Unseen};
        let away = Stands::PutAway;
        let (app, asks) = (Some(Front::App), Some(Front::Asks));
        let (window, picture) = (Some(Calls::Window), Some(Calls::Picture));
        // The app, what is asked, what happened, whether they are here, and whether
        // a window has the front as it is shown.
        for (what, (stands, waits, came, is_here, has_front), sees_) in [
            (
                "they quit an app that is put away with something not sent",
                (PutAway, New, Pressed, false, false),
                (Shown, Shown, asks, None),
            ),
            (
                "they close it in the taskbar, and it says first that it keeps running",
                (PutAway, New, Pressed, false, true),
                (Shown, Shown, asks, None),
            ),
            (
                "they quit a closed app with something not sent",
                (Closed, New, Pressed, false, true),
                (Shown, Shown, asks, None),
            ),
            (
                "they quit while a card waits",
                (PutAway, New, Pressed, false, false),
                (Shown, Shown, asks, None),
            ),
            (
                "they open it by a menu that hands no press on",
                (Open, New, Pressed, false, true),
                (Shown, Shown, asks, None),
            ),
            (
                "they open it by its picture or the Dock, and nothing is asked",
                (PutAway, Nothing, Pressed, false, false),
                (Shown, AsItIs, app, None),
            ),
            (
                "something is asked of them as they are here",
                (Open, New, Asked, true, true),
                (Shown, Shown, asks, None),
            ),
            (
                "they quit an app that is put away, and what asks them first is made",
                (PutAway, New, Asked, true, false),
                (AsItIs, Unseen, None, None),
            ),
            (
                "a card comes as they are at another program",
                (Open, New, Asked, false, false),
                (AsItIs, Unseen, None, window),
            ),
            (
                "they sign out, and went before the question what goes with that is there",
                (Open, New, Asked, false, false),
                (AsItIs, Unseen, None, window),
            ),
            (
                "a card comes while the app is put away",
                (PutAway, New, Asked, false, false),
                (AsItIs, Unseen, None, window),
            ),
            (
                "another comes where the window of the one before is",
                (PutAway, Seen, Asked, false, false),
                (AsItIs, AsItIs, None, window),
            ),
            (
                "a card comes while the app is closed",
                (Closed, New, Asked, false, true),
                (AsItIs, Unseen, None, picture),
            ),
            (
                "they are signed out from elsewhere, and no application is there",
                (Gone, New, Asked, false, false),
                (AsItIs, Behind, None, window),
            ),
            (
                "the same where it would come before them",
                (Gone, New, Asked, false, true),
                (AsItIs, away, None, window),
            ),
            (
                "the panel goes that showed the app",
                (Closed, Nothing, Back, false, true),
                (away, AsItIs, None, window),
            ),
            (
                "a home answers late",
                (Gone, Nothing, Back, false, false),
                (Behind, AsItIs, None, window),
            ),
            (
                "the page of an app that is put away ends by itself",
                (PutAway, Nothing, Back, false, false),
                (away, AsItIs, None, None),
            ),
        ] {
            let happens = Happens {
                app: stands,
                asks: waits,
                came,
                is_here,
                has_front,
            };
            let Sees {
                app,
                asks,
                front,
                calls,
            } = sees(happens);
            assert_eq!((app, asks, front, calls), sees_, "{what}");
        }
    }
}
