// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person is asked, and told, of a newer release of the app.
//!
//! It is one page of the host's own, which opens only while nothing else is
//! up, and stays until the app starts anew or its person closes it. So there
//! is one update at a time, and no card, form or prompt is taken from
//! anybody by a program that ends. What they wrote that is not sent goes with
//! it, so nothing begins or is put in place before the page has said so.

use prima::GateRejection;
use semver::Version;

use super::{Act, Homes, Opened};
use crate::bridge::FormEnd;
use crate::outside::Now;
use crate::system::page::{Page, UpdatePage};
use crate::update::{NotUpdated, is_newer};

/// A newer release that its person hears of.
pub(super) struct Newer {
    version: Version,
    /// By which command the system installs it, once it is fetched for that.
    command: Option<String>,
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
    /// They closed the page. They are not asked about it again before the
    /// program starts anew.
    Over,
}

impl Homes {
    /// There is this release for this system. Its person is asked about it as
    /// soon as nothing else is up, or in the place of an older one that they
    /// have not answered. One that is being fetched is not replaced.
    pub fn newer(&mut self, version: Version, now: Now) -> Vec<Act> {
        let own = self.newer.as_ref().map_or(&self.release, |it| &it.version);
        let fetches = matches!(
            self.newer.as_ref().map(|it| it.step),
            Some(Step::Fetches | Step::Installs)
        );
        if fetches || !is_newer(&version, &self.release) || !is_newer(&version, own) {
            return Vec::new();
        }
        let shown = self.newer.take().and_then(|it| it.shown);
        self.newer = Some(Newer {
            version,
            command: None,
            why: None,
            told: false,
            step: Step::Asks,
            shown,
        });
        self.newer_again(now)
    }

    /// It is fetched and verified. Whether it is put in place now: not where
    /// its person closed the page meanwhile, or wrote something since that is
    /// not sent. They are asked again then.
    pub fn installs(&mut self, now: Now) -> (bool, Vec<Act>) {
        if self.is_unsent() && self.newer.as_ref().is_some_and(|it| !it.told) {
            let (_, asks) = self.update_goes_on(Step::Fetches, Step::Asks, None, now);
            return (false, asks);
        }
        self.update_goes_on(Step::Fetches, Step::Installs, None, now)
    }

    /// It is fetched and verified, and the system installs it by `command`.
    /// Whether it is said: not where its person closed the page meanwhile.
    pub fn fetched(&mut self, command: String, now: Now) -> (bool, Vec<Act>) {
        if let Some(newer) = &mut self.newer {
            newer.command = Some(command);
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

    /// The command is on the clipboard, and nothing is left to be said of
    /// it; or it is not, and the page says why.
    pub fn command_copied(
        &mut self,
        page: u64,
        came: Result<(), GateRejection>,
        now: Now,
    ) -> Vec<Act> {
        if came.is_ok() {
            self.opened.remove(&page);
            if let Some(newer) = &mut self.newer {
                newer.shown = None;
                newer.step = Step::Over;
            }
        }
        let mut acts = Vec::new();
        match came {
            Ok(()) => self.close_page(page, FormEnd::Closed, now, &mut acts),
            Err(why) => {
                let said = self.surface.finish(page, why, now.steady);
                self.surfaced(said, now, &mut acts);
            }
        }
        self.tell(&mut acts);
        acts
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
                };
            }
            Step::Asks | Step::Over => {}
        }
        // A home and an app of two releases may not work together, and then
        // neither does anything with the other.
        let named = |which: &dyn Fn(Option<&Version>) -> bool| {
            let homes = self.homes.iter();
            let which = homes.filter(|it| which(it.sync.home_release()));
            which.map(|it| it.name.clone()).collect()
        };
        UpdatePage::Asks {
            this: self.release.to_string(),
            newer: version,
            older: named(&|of| of.is_some_and(|of| is_newer(&newer.version, of))),
            unknown: named(&|of| of.is_none()),
            unsent: self.unsent(),
            why: newer.why.clone(),
        }
    }
}
