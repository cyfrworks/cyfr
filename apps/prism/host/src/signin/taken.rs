// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a device's key came off its account. Its person is told that where they
//! are asked to sign in again: it may have been somebody else.

use prima::digest::Digest;
use prima::identity::{Change, Entry};
use prima::json::{Value, object};

use crate::outside::Wall;
use crate::wire::{Fields, Unfit};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Taken {
    pub how: How,
    /// When, by the word of the entry that did it.
    pub at: Wall,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum How {
    /// The recovery code replaced every key of the account, then or since.
    Replaced,
    /// The key was taken off by itself.
    Removed,
}

impl How {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Replaced => "replaced",
            Self::Removed => "removed",
        }
    }

    fn parse(name: &str) -> Option<Self> {
        let mut all = [Self::Replaced, Self::Removed].into_iter();
        all.find(|it| it.name() == name)
    }
}

impl Taken {
    /// By what `log`, which follows, lists `kid` no more. None where it lists it,
    /// or never did.
    pub(super) fn by(log: &[Value], kid: &Digest) -> Option<Self> {
        let (mut was_listed, mut taken) = (false, None);
        for entry in log.iter().filter_map(|it| Entry::read(it).ok()) {
            let at = entry.at;
            match entry.change {
                Change::AddKey { key, .. } if key.kid() == *kid => {
                    (was_listed, taken) = (true, None);
                }
                Change::Recover { keys, .. } if keys.iter().any(|key| key.kid() == *kid) => {
                    (was_listed, taken) = (true, None);
                }
                Change::Recover { .. } if was_listed => {
                    let how = How::Replaced;
                    taken = Some(Self { how, at });
                }
                Change::RemoveKey { kid: gone } if gone == *kid => {
                    let how = How::Removed;
                    taken = Some(Self { how, at });
                }
                _ => {}
            }
        }
        taken
    }

    pub(super) fn to_json(self) -> Value {
        object([("how", self.how.name().into()), ("at", self.at.into())])
    }

    pub(super) fn read(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "taken")?;
        fields.only("taken", &["how", "at"], &[])?;
        Ok(Self {
            how: fields.need("how", |it| How::parse(it.as_text()?))?,
            at: fields.need("at", Value::as_integer)?,
        })
    }
}
