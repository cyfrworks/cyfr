// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the driver is started with of its person: the language and the time
//! zone their own browser reported, so that pages read theirs and not the
//! machine's.

use prima::json::{Members, Value, write};

const MAX_LANGUAGE_BYTES: usize = 35;
const MAX_ZONE_PART_BYTES: usize = 32;
const MAX_ZONE_PARTS: usize = 3;

/// A person's language and time zone, each one a browser may be started
/// with, or left out where none is known.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub(crate) struct Person {
    language: Option<String>,
    zone: Option<String>,
}

impl Person {
    /// The person `reported` names: a `locale` and a `time_zone`, either
    /// left out, and nothing else. None where one is not what a browser
    /// takes. `is_zone` says whether the zone database has a zone of a
    /// name: Chrome reads one it does not know as UTC.
    pub(crate) fn read(reported: &Members, is_zone: impl Fn(&str) -> bool) -> Option<Self> {
        let mut person = Self::default();
        for (name, value) in reported.iter() {
            let value = value.as_text()?;
            let (of, stands) = match name {
                "locale" => (&mut person.language, is_language(value)),
                "time_zone" => (&mut person.zone, is_zone_name(value) && is_zone(value)),
                _ => return None,
            };
            *of = stands.then(|| Some(value.to_owned()))?;
        }
        Some(person)
    }

    /// The driver's arguments for them: none for a person of whom nothing
    /// is known, whose pages read the image's own.
    pub(crate) fn args(&self) -> Vec<String> {
        let known = [("locale", &self.language), ("time_zone", &self.zone)];
        let known = known.into_iter().filter_map(|(name, value)| {
            let value = value.as_deref()?;
            Some((name.to_owned(), Value::from(value)))
        });
        let known: Members = known.collect();
        if known.is_empty() {
            return Vec::new();
        }
        vec!["--person".to_owned(), write(&Value::Object(known))]
    }
}

/// A well-formed language tag: 2 or 3 letters, then parts of 1 to 8 letters
/// and digits after hyphens, one of a single character never last.
fn is_language(tag: &str) -> bool {
    let mut parts = tag.split('-');
    let primary = parts.next().unwrap_or_default();
    let is_part = |part: &str| {
        (1..=8).contains(&part.len()) && part.bytes().all(|byte| byte.is_ascii_alphanumeric())
    };
    let last = tag.rsplit('-').next().unwrap_or_default();
    tag.len() <= MAX_LANGUAGE_BYTES
        && (2..=3).contains(&primary.len())
        && primary.bytes().all(|byte| byte.is_ascii_alphabetic())
        && parts.all(is_part)
        && last.len() > 1
}

/// The spelling of a zone's name, which is a path in the database and never
/// one out of it.
fn is_zone_name(name: &str) -> bool {
    let is_part = |part: &str| {
        let in_part = |byte: u8| byte.is_ascii_alphanumeric() || b"_+-".contains(&byte);
        (1..=MAX_ZONE_PART_BYTES).contains(&part.len())
            && part.bytes().all(in_part)
            && part.starts_with(|first: char| first.is_ascii_alphanumeric())
    };
    name.starts_with(|first: char| first.is_ascii_alphabetic())
        && name.split('/').count() <= MAX_ZONE_PARTS
        && name.split('/').all(is_part)
}
