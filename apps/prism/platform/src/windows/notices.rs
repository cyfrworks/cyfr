// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Windows' own notices. They come under the name and the picture of the
//! shortcut that the installer makes, which Windows knows by the app's id: an
//! app that was not installed gives none.

use std::collections::BTreeMap;
use std::sync::{Mutex, OnceLock, PoisonError};

use windows::Data::Xml::Dom::XmlDocument;
use windows::Foundation::TypedEventHandler;
use windows::UI::Notifications::{ToastNotification, ToastNotificationManager, ToastTemplateType};
use windows::core::{HSTRING, Result};

/// The id of the shortcut (`tauri.conf.json`), and the one group there is.
const APP: &str = "run.cyfr.app";
const GROUP: &str = "cyfr";

static TELLS: OnceLock<Box<dyn Fn(u64) + Send + Sync>> = OnceLock::new();

/// Those that were given. Windows tells of a press for as long as the program
/// holds on to the one that is pressed.
static GIVEN: Mutex<BTreeMap<u64, ToastNotification>> = Mutex::new(BTreeMap::new());

/// Has `tells` told the place of each notice that is pressed. What a program
/// before this one gave leads nowhere, and goes.
pub fn hears(tells: impl Fn(u64) + Send + Sync + 'static) {
    if TELLS.set(Box::new(tells)).is_ok() {
        clears();
    }
}

/// Gives the notice of `place`, in the place of the one before that had it.
/// Where Windows gives none, as its person may have it, there is none.
pub fn gives(place: u64, title: &str, says: &str) {
    match given(place, title, says) {
        Ok(notice) => {
            let mut given = GIVEN.lock().unwrap_or_else(PoisonError::into_inner);
            given.insert(place, notice);
        }
        Err(why) => eprintln!("Windows shows no notice: {why}"),
    }
}

/// What is said is put in as text, and is no markup whatever it is.
fn written(title: &str, says: &str) -> Result<XmlDocument> {
    let document = ToastNotificationManager::GetTemplateContent(ToastTemplateType::ToastText02)?;
    let lines = document.GetElementsByTagName(&HSTRING::from("text"))?;
    for (nth, line) in [(0, title), (1, says)] {
        let text = document.CreateTextNode(&HSTRING::from(line))?;
        lines.Item(nth)?.AppendChild(&text)?;
    }
    Ok(document)
}

fn given(place: u64, title: &str, says: &str) -> Result<ToastNotification> {
    let notice = ToastNotification::CreateToastNotification(&written(title, says)?)?;
    notice.SetTag(&HSTRING::from(place.to_string()))?;
    notice.SetGroup(&HSTRING::from(GROUP))?;
    notice.Activated(&TypedEventHandler::new(move |_, _| {
        if let Some(tells) = TELLS.get() {
            tells(place);
        }
        Ok(())
    }))?;
    let app = HSTRING::from(APP);
    ToastNotificationManager::CreateToastNotifierWithId(&app)?.Show(&notice)?;
    Ok(notice)
}

pub fn takes_back(place: u64) {
    let mut given = GIVEN.lock().unwrap_or_else(PoisonError::into_inner);
    if given.remove(&place).is_some() {
        let (tag, group) = (HSTRING::from(place.to_string()), HSTRING::from(GROUP));
        // One that its person put away is not there any more.
        let _ = ToastNotificationManager::History()
            .and_then(|all| all.RemoveGroupedTagWithId(&tag, &group, &HSTRING::from(APP)));
    }
}

/// Takes every one back, as the program ends.
pub fn clears() {
    GIVEN.lock().unwrap_or_else(PoisonError::into_inner).clear();
    let _ =
        ToastNotificationManager::History().and_then(|all| all.ClearWithId(&HSTRING::from(APP)));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_a_notice_says_is_text_and_no_markup() {
        let document = written("<b>Alice & Bob</b>", "@mira sent a message.").unwrap();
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
