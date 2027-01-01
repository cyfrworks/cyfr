// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Windows' own notices. They come under the name and the picture of the
//! shortcut that the installer makes, which Windows knows by the app's id: an
//! app that was not installed gives none.
//!
//! Windows tells a program of a press in its list of notices by a class of COM
//! that is registered, or by starting it with a link. It is the link here, whose
//! scheme the installer registers: the second start hands it to the program that
//! runs, with the right to the front. Anybody may open a link, so that of a
//! notice has a secret.

use std::collections::BTreeMap;
use std::sync::{Mutex, MutexGuard, PoisonError};

use prism_host::outside::{Draw as _, SystemDraw};
use windows::Data::Xml::Dom::XmlDocument;
use windows::UI::Notifications::{
    NotificationSetting, ToastNotification, ToastNotificationManager, ToastTemplateType,
};
use windows::core::{HSTRING, Result};

/// The id of the shortcut (`tauri.conf.json`), and the one group there is.
const APP: &str = "run.cyfr.app";
const GROUP: &str = "cyfr";

/// What the link of a notice begins with. Its secret is the rest.
const LINK: &str = "run.cyfr.app:/notice/";

/// The secret of each notice that was given, by its place.
struct Given(BTreeMap<u64, String>);

static GIVEN: Mutex<Given> = Mutex::new(Given(BTreeMap::new()));

/// Nobody asks Windows for anything with it in hand: a thread that waits for
/// Windows may be told of a link meanwhile.
fn given() -> MutexGuard<'static, Given> {
    GIVEN.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Given {
    /// A link for the notice of `place`. That of the one before leads nowhere.
    fn links(&mut self, place: u64) -> String {
        let mut secret = [0; 16];
        SystemDraw.fill(&mut secret);
        let secret = format!("{:032x}", u128::from_be_bytes(secret));
        let link = format!("{LINK}{secret}");
        self.0.insert(place, secret);
        link
    }

    /// The place of the notice whose link `link` is.
    fn place(&self, link: &str) -> Option<u64> {
        let secret = link.strip_prefix(LINK)?;
        let mut given = self.0.iter();
        given.find_map(|(place, its)| (its == secret).then_some(*place))
    }
}

/// The place of the notice that was pressed, where the program was started again
/// by that with `link`.
pub fn pressed(link: &str) -> Option<u64> {
    given().place(link)
}

/// Gives the notice of `place`, in the place of the one before that had it.
/// Where Windows gives none, as its person may have it, there is none.
pub fn gives(place: u64, title: &str, says: &str) {
    let link = given().links(place);
    if let Err(why) = shows(place, title, says, &link) {
        eprintln!("Windows shows no notice: {why}");
    }
}

/// What is said is put in as text, and is no markup whatever it is.
fn written(title: &str, says: &str, link: &str) -> Result<XmlDocument> {
    let document = ToastNotificationManager::GetTemplateContent(ToastTemplateType::ToastText02)?;
    let lines = document.GetElementsByTagName(&HSTRING::from("text"))?;
    for (nth, line) in [(0, title), (1, says)] {
        let text = document.CreateTextNode(&HSTRING::from(line))?;
        lines.Item(nth)?.AppendChild(&text)?;
    }
    let notice = document.DocumentElement()?;
    for (name, value) in [("activationType", "protocol"), ("launch", link)] {
        notice.SetAttribute(&HSTRING::from(name), &HSTRING::from(value))?;
    }
    Ok(document)
}

fn shows(place: u64, title: &str, says: &str, link: &str) -> Result<()> {
    let notice = ToastNotification::CreateToastNotification(&written(title, says, link)?)?;
    notice.SetTag(&HSTRING::from(place.to_string()))?;
    notice.SetGroup(&HSTRING::from(GROUP))?;
    let app = HSTRING::from(APP);
    ToastNotificationManager::CreateToastNotifierWithId(&app)?.Show(&notice)
}

/// Whether its person sees any. An app that was not installed is refused.
pub fn are_shown() -> bool {
    let notifier = ToastNotificationManager::CreateToastNotifierWithId(&HSTRING::from(APP));
    let setting = notifier.and_then(|it| it.Setting());
    setting.is_ok_and(|it| it == NotificationSetting::Enabled)
}

pub fn takes_back(place: u64) {
    let stood = given().0.remove(&place).is_some();
    if stood {
        let (tag, group) = (HSTRING::from(place.to_string()), HSTRING::from(GROUP));
        // One that its person put away is not there any more.
        let _ = ToastNotificationManager::History()
            .and_then(|all| all.RemoveGroupedTagWithId(&tag, &group, &HSTRING::from(APP)));
    }
}

/// Takes every one back, as the program ends, and as it begins what one before it
/// gave.
pub fn clears() {
    given().0.clear();
    let _ =
        ToastNotificationManager::History().and_then(|all| all.ClearWithId(&HSTRING::from(APP)));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_a_notice_says_is_text_and_no_markup() {
        let link = Given(BTreeMap::new()).links(7);
        let document = written("<b>Alice & Bob</b>", "@mira sent a message.", &link).unwrap();
        let lines = document
            .GetElementsByTagName(&HSTRING::from("text"))
            .unwrap();
        let line = |nth| lines.Item(nth).unwrap().InnerText().unwrap().to_string();
        assert_eq!(lines.Length().unwrap(), 2);
        assert_eq!(
            [line(0), line(1)],
            ["<b>Alice & Bob</b>", "@mira sent a message."]
        );
        let bold = document.GetElementsByTagName(&HSTRING::from("b")).unwrap();
        assert_eq!(bold.Length().unwrap(), 0);
        let notice = document.DocumentElement().unwrap();
        let its = |name| notice.GetAttribute(&HSTRING::from(name)).unwrap();
        assert_eq!(its("activationType").to_string(), "protocol");
        assert_eq!(its("launch").to_string(), link);
    }

    /// Anybody may open a link of the app's: a page, and a program.
    #[test]
    fn a_link_is_of_the_one_notice_that_stands() {
        let mut given = Given(BTreeMap::new());
        let (first, other) = (given.links(7), given.links(8));
        assert_eq!(given.place(&first), Some(7));
        assert_eq!(given.place(&other), Some(8));
        let next = given.links(7);
        assert_eq!(given.place(&next), Some(7));
        for none in [&first, LINK, "run.cyfr.app:/notice/7", &next[LINK.len()..]] {
            assert_eq!(given.place(none), None, "{none}");
        }
    }

    /// An app that Windows knows no shortcut of is refused or passed over, and
    /// goes on.
    #[test]
    fn one_that_is_not_shown_ends_nothing() {
        gives(7, "Alice", "@mira sent a message.");
        takes_back(7);
        takes_back(7);
        clears();
    }
}
