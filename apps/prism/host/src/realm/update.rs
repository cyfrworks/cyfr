// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person is asked, and told, of a newer release of the app.
//!
//! It is one page of the host's own, which opens only while nothing else is
//! up, and stays until the app starts anew or its person closes it. So there
//! is one update at a time, and no card, form or prompt is taken from
//! anybody by a program that ends. What they wrote that is not sent goes with
//! it, so nothing begins or is put in place before the page has said so.
//!
//! **It comes by itself only as the program starts.** A release that is
//! found later, or that its person said "not now" to, waits: the program's
//! menus name it (`update_waits`) and lead back to the page (`asks_update`).

use prima::GateRejection;
use semver::Version;

use super::{Act, Homes, Opened};
use crate::links::RELEASES;
use crate::outside::Now;
use crate::system::page::{Page, UpdatePage};
use crate::update::{NotUpdated, is_newer};

/// A newer release that its person hears of.
pub(super) struct Newer {
    version: Version,
    /// By which command the system installs it, once it is fetched for that,
    /// and whether that is on the clipboard.
    command: Option<String>,
    copied: bool,
    /// Why it came to nothing before.
    why: Option<String>,
    /// Its person agreed where it stood there that what is not sent goes.
    told: bool,
    step: Step,
    /// What the page says, which has this number.
    shown: Option<(u64, Page)>,
}

#[cfg(test)]
impl Newer {
    pub(super) fn page(&self) -> Option<u64> {
        self.shown.as_ref().map(|(number, _)| *number)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Step {
    /// Its person was not asked yet, or is being asked.
    Asks,
    Fetches,
    Installs,
    /// The system is to install it, and its person has the command.
    Fetched,
    /// It waits in the menus: the page does not come before its person asks
    /// for it there.
    Over,
}

impl Homes {
    /// There is this release for this system. Where it was found as the
    /// program started (`at_start`), its person is asked about it as soon as
    /// nothing else is up. It takes the place of an older one, on the page
    /// where that stands. One that is being fetched is not replaced.
    pub fn newer(&mut self, version: Version, at_start: bool, now: Now) -> Vec<Act> {
        let own = self.newer.as_ref().map_or(&self.release, |it| &it.version);
        let fetches = matches!(
            self.newer.as_ref().map(|it| it.step),
            Some(Step::Fetches | Step::Installs)
        );
        if fetches || !is_newer(&version, &self.release) || !is_newer(&version, own) {
            return Vec::new();
        }
        let shown = self.newer.take().and_then(|it| it.shown);
        let asks = at_start || shown.is_some();
        self.newer = Some(Newer {
            version,
            command: None,
            copied: false,
            why: None,
            told: false,
            step: if asks { Step::Asks } else { Step::Over },
            shown,
        });
        self.newer_again(now)
    }

    /// The newer release there is, for as long as the program is not it:
    /// what its menus name.
    pub fn update_waits(&self) -> Option<&Version> {
        self.newer.as_ref().map(|it| &it.version)
    }

    /// Its person asks for the page of that release, from a menu: it comes as
    /// soon as nothing else is up, and says how far the update is.
    pub fn asks_update(&mut self, now: Now) -> Vec<Act> {
        if let Some(newer) = self.newer.as_mut().filter(|it| it.step == Step::Over) {
            newer.step = match &newer.command {
                Some(_) => Step::Fetched,
                None => Step::Asks,
            };
        }
        self.newer_again(now)
    }

    /// It is fetched and verified. Whether it is put in place now: not where
    /// its person closed the page meanwhile, or wrote something since that is
    /// not sent, nor while everything may be removed by the next start, as they were
    /// told (`owed`). They are asked again then.
    pub fn installs(&mut self, now: Now) -> (bool, Vec<Act>) {
        let is_told = self.newer.as_ref().is_none_or(|it| it.told);
        if self.owes.is_unsettled() || self.is_unsent() && !is_told {
            let (_, asks) = self.update_goes_on(Step::Fetches, Step::Asks, None, now);
            return (false, asks);
        }
        self.update_goes_on(Step::Fetches, Step::Installs, None, now)
    }

    /// It is fetched and verified, and the system installs it by `command`.
    /// Whether it is said: not where its person closed the page meanwhile.
    pub fn fetched(&mut self, command: String, now: Now) -> (bool, Vec<Act>) {
        if let Some(newer) = &mut self.newer {
            (newer.command, newer.copied) = (Some(command), false);
        }
        self.update_goes_on(Step::Fetches, Step::Fetched, None, now)
    }

    /// The app is still the one it was. Its person is told why, and may try
    /// again.
    pub fn not_updated(&mut self, why: &NotUpdated, now: Now) -> Vec<Act> {
        let why = Some(why.why());
        let (_, mut acts) = self.update_goes_on(Step::Fetches, Step::Asks, why.clone(), now);
        acts.extend(self.update_goes_on(Step::Installs, Step::Asks, why, now).1);
        acts
    }

    fn update_goes_on(
        &mut self,
        from: Step,
        to: Step,
        why: Option<String>,
        now: Now,
    ) -> (bool, Vec<Act>) {
        let Some(newer) = self.newer.as_mut().filter(|it| it.step == from) else {
            return (false, Vec::new());
        };
        newer.step = to;
        newer.why = why;
        (true, self.newer_again(now))
    }

    pub(super) fn update_begins(&mut self, page: u64, now: Now, acts: &mut Vec<Act>) {
        let is_unsent = self.is_unsent();
        let Some(newer) = &mut self.newer else {
            return;
        };
        if let (Step::Fetched, Some(command)) = (newer.step, newer.command.clone()) {
            acts.push(Act::CopyCommand { page, command });
            return;
        }
        newer.told = matches!(&newer.shown, Some((_, Page::Update(UpdatePage::Asks { unsent, .. })))
            if !unsent.is_empty());
        if is_unsent && !newer.told {
            return acts.extend(self.newer_again(now));
        }
        newer.step = Step::Fetches;
        newer.why = None;
        acts.push(Act::Update(newer.version.clone()));
        acts.extend(self.newer_again(now));
    }

    /// The command is on the clipboard, and the page says so and stands: it
    /// says what to do with it. Or it is not, and the page says why.
    pub fn command_copied(
        &mut self,
        page: u64,
        came: Result<(), GateRejection>,
        now: Now,
    ) -> Vec<Act> {
        match came {
            Ok(()) => {
                if let Some(newer) = &mut self.newer {
                    newer.copied = true;
                }
                let mut acts = self.newer_again(now);
                // The page stood as it was sent from, where it said so before.
                let again = self.newer.as_ref().and_then(|it| it.shown.clone());
                if let Some((number, said)) = again.filter(|(number, _)| *number == page) {
                    let shown = self.surface.replace_page(number, said, now.steady);
                    self.surfaced(shown, now, &mut acts);
                }
                self.tell(&mut acts);
                acts
            }
            Err(why) => {
                let mut acts = Vec::new();
                let said = self.surface.finish(page, why, now.steady);
                self.surfaced(said, now, &mut acts);
                self.tell(&mut acts);
                acts
            }
        }
    }

    /// Its person wrote something that is not sent since they agreed: that was of less.
    /// They are asked again before it is put in place.
    pub(super) fn agrees_no_more(&mut self) {
        if let Some(newer) = &mut self.newer {
            newer.told = false;
        }
    }

    /// The page is gone: its person closed it, or there is no surface.
    pub(super) fn update_closed(&mut self, acts: &mut Vec<Act>) {
        let Some(newer) = &mut self.newer else {
            return;
        };
        newer.shown = None;
        match newer.step {
            Step::Asks | Step::Fetched | Step::Over => newer.step = Step::Over,
            Step::Fetches => {
                newer.step = Step::Over;
                acts.push(Act::StopUpdate);
            }
            // The program ends in a moment, and nothing else may begin. The
            // page is there again.
            Step::Installs => {}
        }
    }

    /// Whether there is something to say of it, and nothing else is up.
    pub(super) fn newer_is_due(&self) -> bool {
        let waits = |it: &Newer| it.shown.is_none() && it.step != Step::Over;
        self.newer.as_ref().is_some_and(waits) && self.surface.busy().is_none()
    }

    /// Opens the page where it is due, and has it say what is so now.
    pub(super) fn newer_again(&mut self, now: Now) -> Vec<Act> {
        let Some(newer) = &self.newer else {
            return Vec::new();
        };
        let page = Page::Update(self.says_of(newer));
        let shown = newer.shown.as_ref();
        let (number, acts) = match shown {
            Some((_, said)) if *said == page => return Vec::new(),
            Some((number, _)) => {
                let (number, page) = (*number, page.clone());
                let again = self.on_surface(now, |it| it.replace_page(number, page, now.steady));
                (number, again)
            }
            None if self.newer_is_due() => {
                let (number, shown) = self.surface.queue_page(None, page.clone(), now.steady);
                self.opened.insert(number, Opened::Update);
                (number, self.on_surface(now, |_| shown))
            }
            None => return Vec::new(),
        };
        if let Some(newer) = &mut self.newer {
            newer.shown = Some((number, page));
        }
        acts
    }

    fn says_of(&self, newer: &Newer) -> UpdatePage {
        let version = newer.version.to_string();
        match newer.step {
            Step::Fetches => return UpdatePage::Fetching { newer: version },
            Step::Installs => return UpdatePage::Installing { newer: version },
            Step::Fetched => {
                let command = newer.command.clone().unwrap_or_default();
                return UpdatePage::Fetched {
                    newer: version,
                    command,
                    copied: newer.copied,
                };
            }
            Step::Asks | Step::Over => {}
        }
        // A home and an app of two releases may not work together, and then
        // neither does anything with the other.
        let named = |which: &dyn Fn(Option<&Version>) -> bool| {
            let homes = self.homes.iter();
            let which = homes.filter(|it| which(it.sync.home_release()));
            which.map(|it| self.told_apart(it)).collect()
        };
        UpdatePage::Asks {
            this: self.release.to_string(),
            newer: version,
            older: named(&|of| of.is_some_and(|of| is_newer(&newer.version, of))),
            unknown: named(&|of| of.is_none()),
            unsent: self.unsent(),
            why: newer.why.clone(),
            notes: RELEASES.to_owned(),
        }
    }
}
