// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a message of a Locus wire that is one JSON object is read and
//! written: its members exactly its own, each of its type. `records!`
//! declares the ones whose members only stand side by side, and a message
//! whose members depend on one another says so in its own `Record`.

use prima::json::{self, Members, Value};

/// A type a member is of: how a value of it is read and written.
pub(super) trait Typed: Sized {
    /// The most of it one list holds: the brain wire's own bound, and more
    /// than a browser has windows or tabs.
    const LISTED: usize = 1_000;

    fn read(value: Value) -> Option<Self>;
    fn write(&self) -> Value;
}

/// A count: a whole number from 0.
impl Typed for u64 {
    fn read(value: Value) -> Option<Self> {
        if let Value::Integer(count) = value {
            count.as_u64()
        } else {
            None
        }
    }

    fn write(&self) -> Value {
        (*self).into()
    }
}

impl Typed for bool {
    fn read(value: Value) -> Option<Self> {
        value.as_bool()
    }

    fn write(&self) -> Value {
        Value::Bool(*self)
    }
}

impl Typed for String {
    fn read(value: Value) -> Option<Self> {
        if let Value::Text(text) = value {
            Some(text)
        } else {
            None
        }
    }

    fn write(&self) -> Value {
        self.as_str().into()
    }
}

impl Typed for Members {
    fn read(value: Value) -> Option<Self> {
        if let Value::Object(members) = value {
            Some(members)
        } else {
            None
        }
    }

    fn write(&self) -> Value {
        Value::Object(self.clone())
    }
}

impl<T: Typed> Typed for Vec<T> {
    fn read(value: Value) -> Option<Self> {
        if let Value::List(items) = value {
            let fits = items.len() <= T::LISTED;
            fits.then(|| items.into_iter().map(T::read).collect())?
        } else {
            None
        }
    }

    fn write(&self) -> Value {
        Value::List(self.iter().map(T::write).collect())
    }
}

/// Texts of a grammar. Each prints as its length alone, since a program's
/// words can be in any.
macro_rules! texts {
    ($($(#[$doc:meta])* $name:ident: $of:expr;)+) => {$(
        $(#[$doc])*
        #[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
        pub(crate) struct $name(String);

        impl $name {
            /// None for a text that is none.
            pub(crate) fn new(text: impl Into<String>) -> Option<Self> {
                let text = text.into();
                let is_one: fn(&str) -> bool = $of;
                is_one(&text).then_some(Self(text))
            }

            pub(crate) fn as_str(&self) -> &str {
                &self.0
            }
        }

        impl ::std::fmt::Debug for $name {
            fn fmt(&self, f: &mut ::std::fmt::Formatter<'_>) -> ::std::fmt::Result {
                write!(f, "{} of {} bytes", stringify!($name), self.0.len())
            }
        }

        impl $crate::locus::members::Typed for $name {
            fn read(value: ::prima::json::Value) -> Option<Self> {
                Self::new(String::read(value)?)
            }

            fn write(&self) -> ::prima::json::Value {
                self.0.as_str().into()
            }
        }
    )+};
}
pub(super) use texts;

/// The wire's fixed vocabularies, each word once and in the vectors' order.
macro_rules! words {
    ($($(#[$doc:meta])* $name:ident { $($(#[$case_doc:meta])* $case:ident = $word:literal,)+ })+) => {$(
        $(#[$doc])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq)]
        pub(crate) enum $name {
            $($(#[$case_doc])* $case,)+
        }

        impl $name {
            pub(crate) const ALL: &'static [Self] = &[$(Self::$case,)+];

            pub(crate) const fn word(self) -> &'static str {
                match self {
                    $(Self::$case => $word,)+
                }
            }

            pub(crate) fn of(word: &str) -> Option<Self> {
                Self::ALL.iter().copied().find(|it| it.word() == word)
            }
        }

        impl $crate::locus::members::Typed for $name {
            fn read(value: ::prima::json::Value) -> Option<Self> {
                Self::of(value.as_text()?)
            }

            fn write(&self) -> ::prima::json::Value {
                self.word().into()
            }
        }
    )+};
}
pub(super) use words;

/// Types that carry what people and programs said: each prints as its name
/// alone.
macro_rules! unsaid {
    ($($name:ident),+ $(,)?) => {$(
        impl ::std::fmt::Debug for $name {
            fn fmt(&self, f: &mut ::std::fmt::Formatter<'_>) -> ::std::fmt::Result {
                f.write_str(stringify!($name))
            }
        }
    )+};
}
pub(super) use unsaid;

/// Members that stand together, as an object of their own or among those of
/// a message.
pub(super) trait Record: Sized {
    fn take(members: &mut Taken) -> Option<Self>;
    fn give(&self, made: Made) -> Made;
}

/// Records, each member by the name the wire has for it: its field's own,
/// or the one after it. One that is an `Option` may be left out.
macro_rules! records {
    (@name $field:ident) => { stringify!($field) };
    (@name $field:ident $wire:literal) => { $wire };
    ($($(#[$doc:meta])* $name:ident {
        $($(#[$field_doc:meta])* $field:ident $($wire:literal)?: $ty:ty,)+
    })+) => {$(
        $(#[$doc])*
        #[derive(Clone, PartialEq)]
        pub(crate) struct $name {
            $($(#[$field_doc])* pub(crate) $field: $ty,)+
        }

        impl $crate::locus::members::Record for $name {
            fn take(members: &mut $crate::locus::members::Taken) -> Option<Self> {
                Some(Self {
                    $($field: members.take(records!(@name $field $($wire)?))?,)+
                })
            }

            fn give(
                &self,
                made: $crate::locus::members::Made,
            ) -> $crate::locus::members::Made {
                made$(.with(records!(@name $field $($wire)?), &self.$field))+
            }
        }

        $crate::locus::members::unsaid!($name);
    )+};
}
pub(super) use records;

impl<T: Record> Typed for T {
    fn read(value: Value) -> Option<Self> {
        Taken(Members::read(value)?).record()
    }

    fn write(&self) -> Value {
        self.give(Made::default()).value()
    }
}

/// A member of an object: one that is always there, or one that may be left
/// out.
pub(super) trait Member: Sized {
    fn take(value: Option<Value>) -> Option<Self>;
    fn give(&self) -> Option<Value>;
}

impl<T: Typed> Member for T {
    fn take(value: Option<Value>) -> Option<Self> {
        value.and_then(T::read)
    }

    fn give(&self) -> Option<Value> {
        Some(self.write())
    }
}

/// One that is there and is not of its type, `null` among them, is no
/// member.
impl<T: Typed> Member for Option<T> {
    fn take(value: Option<Value>) -> Option<Self> {
        match value {
            None => Some(None),
            Some(value) => T::read(value).map(Some),
        }
    }

    fn give(&self) -> Option<Value> {
        self.as_ref().map(T::write)
    }
}

/// An object's members, each taken once. What is left when a reader is done
/// is a member its message does not have.
pub(super) struct Taken(Members);

impl Taken {
    pub(super) fn of(members: Members) -> Self {
        Self(members)
    }

    pub(super) fn take<M: Member>(&mut self, name: &str) -> Option<M> {
        M::take(self.0.remove(name))
    }

    /// `read`, where nothing is left.
    pub(super) fn all<T>(self, read: T) -> Option<T> {
        self.0.is_empty().then_some(read)
    }

    /// The record these are, and nothing beside it.
    pub(super) fn record<R: Record>(mut self) -> Option<R> {
        let read = R::take(&mut self)?;
        self.all(read)
    }

    /// The one member there is, `name`.
    pub(super) fn one<M: Member>(mut self, name: &str) -> Option<M> {
        let read = self.take(name)?;
        self.all(read)
    }
}

/// An object being given its members.
#[derive(Default)]
pub(super) struct Made(Members);

impl Made {
    /// The object of the message `name`.
    pub(super) fn message(name: &str) -> Self {
        Self::default().with("t", &name.to_owned())
    }

    pub(super) fn with<M: Member>(mut self, name: &str, member: &M) -> Self {
        if let Some(value) = member.give() {
            self.0.insert(name.to_owned(), value);
        }
        self
    }

    /// Leaves out what is not so.
    pub(super) fn flag(self, name: &str, is: bool) -> Self {
        self.with(name, &is.then_some(true))
    }

    pub(super) fn value(self) -> Value {
        Value::Object(self.0)
    }

    pub(super) fn line(self) -> String {
        json::write(&self.value())
    }
}
