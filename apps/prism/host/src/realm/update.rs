// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person is asked, or told, of a newer release of the app.

use semver::Version;

use super::{Act, Homes, Opened};
use crate::outside::Now;
use crate::system::page::Fact;
use crate::system::port::Asks;
use crate::update::{NotUpdated, is_newer};

fn fact(label: &str, value: String) -> Fact {
    Fact {
        label: label.to_owned(),
        value,
        untrusted: false,
    }
}

impl Homes {
    /// There is this release. Its person is asked whether the app is to
    /// become it or, where the system and not the app installs it, told by
    /// which `command`. It is said of each release once, until the program
    /// ends.
    pub fn newer(&mut self, version: Version, command: Option<String>, now: Now) -> Vec<Act> {
        if !is_newer(&version, &self.release) || self.said.as_ref() == Some(&version) {
            return Vec::new();
        }
        self.said = Some(version.clone());
        let mut facts = self.of_newer(&version);
        if let Some(command) = command {
            facts.push(fact("Install it with", command));
            return self.on_surface(now, |surface| {
                surface.ask_last(Asks::Newer, facts, now.steady).1
            });
        }
        self.ask_update(version, facts, now)
    }

    /// The app is still the one it was. Its person is asked again.
    pub fn not_updated(&mut self, version: Version, why: NotUpdated, now: Now) -> Vec<Act> {
        let mut facts = vec![fact("Not updated", why.why().to_owned())];
        facts.extend(self.of_newer(&version));
        self.ask_update(version, facts, now)
    }

    fn ask_update(&mut self, version: Version, facts: Vec<Fact>, now: Now) -> Vec<Act> {
        let (number, shown) = self.surface.ask_last(Asks::Update, facts, now.steady);
        self.opened.insert(number, Opened::Update(version));
        self.on_surface(now, |_| shown)
    }

    /// What it is, and which homes it may leave behind: a home and an app of
    /// two releases may not work together, and then neither does anything.
    fn of_newer(&self, version: &Version) -> Vec<Fact> {
        let mut facts = vec![
            fact("This app", self.release.to_string()),
            fact("The newer one", version.to_string()),
        ];
        let named = |which: &dyn Fn(Option<&Version>) -> bool| {
            let homes = self.homes.iter();
            let which = homes.filter(|it| which(it.sync.home_release()));
            let names: Vec<&str> = which.map(|it| it.name.as_str()).collect();
            names.join(", ")
        };
        let older = named(&|of| of.is_some_and(|of| is_newer(version, of)));
        let unknown = named(&|of| of.is_none());
        for (label, names) in [
            ("Older CYFRs, which may need an update too", older),
            ("CYFRs that have not said how old they are", unknown),
        ] {
            if !names.is_empty() {
                facts.push(fact(label, names));
            }
        }
        facts
    }
}
