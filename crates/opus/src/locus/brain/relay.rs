// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program asks its providers with a key it does not have, as the home
//! and its driver pass that on.
//!
//! These lines are of no work and stand beside the one command at a time the
//! rest of the wire is: each is about one request, by the id its driver gave
//! it, and neither side sends more of a body than the other said it takes.
//! None of them holds a key, and none names a host.

use prima::b64;
use prima::json::Value;

use crate::locus::members::{Taken, Typed, records, texts, unsaid, words};

use super::value::Id;

/// The most bytes of a request's path, and of all its headers' names and
/// values, or an answer's.
pub(crate) const MAX_PATH_BYTES: usize = 4_096;
pub(crate) const MAX_HEADERS: usize = 64;
pub(crate) const MAX_HEADERS_BYTES: usize = 16_384;
const MAX_HEADER_NAME_BYTES: usize = 128;
/// The most bytes of one line's piece of a body, and of a request's whole.
pub(crate) const MAX_DATA_BYTES: usize = 65_536;
pub(crate) const MAX_REQUEST_BYTES: u64 = 32 << 20;
/// How many requests of one session go on at once.
pub(crate) const MAX_REQUESTS: usize = 8;

/// What a driver says of a request.
#[derive(Clone, PartialEq)]
pub(crate) enum Asked {
    Request(Request),
    /// The next of its body.
    Body(Piece),
    /// So many more bytes of the answer are taken.
    More(More),
    /// Its program waits for it no longer.
    Dropped(Id),
}

/// What the home says of one.
#[derive(Clone, PartialEq)]
pub(crate) enum Told {
    /// So many more bytes of its body are taken.
    More(More),
    Response(Response),
    /// The next of the answer.
    Body(Piece),
    Over(End),
}

records! {
    Request {
        id: Id,
        provider: Provider,
        method: Verb,
        /// Past the provider's base address, its query with it.
        path: Path,
        headers: Headers,
        /// How long its body is.
        bytes: u64,
    }

    Response {
        id: Id,
        status: Status,
        headers: Headers,
    }

    Piece {
        id: Id,
        data: Data,
    }

    More {
        id: Id,
        bytes: u64,
    }

    /// The end of a request: its answer is whole, or why it is not.
    End {
        id: Id,
        why: Option<Unsent>,
    }

    Header {
        name: HeaderName,
        value: HeaderValue,
    }
}

words! {
    /// Whose key a program may ask with.
    Provider {
        Anthropic = "anthropic",
        OpenAi = "openai",
        Xai = "xai",
    }

    Verb {
        Get = "GET",
        Post = "POST",
    }

    /// Why a request has no whole answer.
    Unsent {
        /// The key may not be used, or not for this.
        Refused = "refused",
        /// It is none the provider's key is for.
        Unfit = "unfit",
        Busy = "busy",
        /// It did not get to the provider.
        Unreached = "unreached",
        /// It may have, and no whole answer came.
        Broken = "broken",
    }
}

texts! {
    Path: |text| {
        let plain = |b: u8| b.is_ascii_graphic() && b != b'#' && b != b'\\';
        text.starts_with('/') && text.len() <= MAX_PATH_BYTES && text.bytes().all(plain)
    };

    HeaderName: |text| {
        let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b"-_".contains(&b);
        (1..=MAX_HEADER_NAME_BYTES).contains(&text.len()) && text.bytes().all(plain)
    };

    HeaderValue: |text| text.bytes().all(|b| b == b'\t' || (b' '..=b'~').contains(&b));
}

unsaid!(Asked, Told, Headers, Data);

/// A request's headers, or an answer's.
#[derive(Clone, PartialEq)]
pub(crate) struct Headers(Vec<Header>);

impl Headers {
    /// None where they are more than a line carries.
    fn new(headers: Vec<Header>) -> Option<Self> {
        let bytes = |it: &Header| it.name.as_str().len() + it.value.as_str().len();
        let fits = headers.len() <= MAX_HEADERS
            && headers.iter().map(bytes).sum::<usize>() <= MAX_HEADERS_BYTES;
        fits.then_some(Self(headers))
    }

    /// As many of `headers` as a line carries, those it has no way to spell
    /// left out.
    pub(crate) fn fitting(headers: Vec<(String, String)>) -> Self {
        let mut kept = Self(Vec::new());
        for (name, value) in headers {
            let name = HeaderName::new(name.to_ascii_lowercase());
            let Some((name, value)) = name.zip(HeaderValue::new(value)) else {
                continue;
            };
            kept.0.push(Header { name, value });
            if Self::new(kept.0.clone()).is_none() {
                kept.0.pop();
            }
        }
        kept
    }

    pub(crate) fn pairs(&self) -> impl Iterator<Item = (&str, &str)> {
        let headers = self.0.iter();
        headers.map(|it| (it.name.as_str(), it.value.as_str()))
    }
}

impl Typed for Headers {
    fn read(value: Value) -> Option<Self> {
        Self::new(Vec::read(value)?)
    }

    fn write(&self) -> Value {
        self.0.write()
    }
}

/// A piece of a body, of at least one byte.
#[derive(Clone, PartialEq)]
pub(crate) struct Data(Vec<u8>);

impl Data {
    pub(crate) fn new(bytes: Vec<u8>) -> Option<Self> {
        let fits = (1..=MAX_DATA_BYTES).contains(&bytes.len());
        fits.then_some(Self(bytes))
    }

    pub(crate) fn bytes(self) -> Vec<u8> {
        self.0
    }
}

impl Typed for Data {
    fn read(value: Value) -> Option<Self> {
        Self::new(b64::decode(value.as_text()?)?)
    }

    fn write(&self) -> Value {
        b64::encode(&self.0).as_str().into()
    }
}

/// The status of an answer that is one: none is still to come after it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Status(u16);

impl Status {
    pub(crate) fn new(status: u16) -> Option<Self> {
        (200..=599).contains(&status).then_some(Self(status))
    }
}

impl Typed for Status {
    fn read(value: Value) -> Option<Self> {
        Self::new(u16::try_from(u64::read(value)?).ok()?)
    }

    fn write(&self) -> Value {
        u64::from(self.0).into()
    }
}

/// The providers a command names, each once.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Providers(Vec<Provider>);

impl Providers {
    /// None where one is named twice.
    pub(crate) fn new(providers: Vec<Provider>) -> Option<Self> {
        let is_new = |(at, it): (usize, &Provider)| !providers[..at].contains(it);
        let once = providers.iter().enumerate().all(is_new);
        once.then_some(Self(providers))
    }
}

impl Typed for Providers {
    fn read(value: Value) -> Option<Self> {
        Self::new(Vec::read(value)?)
    }

    fn write(&self) -> Value {
        self.0.write()
    }
}

impl Asked {
    /// The message's name.
    pub(crate) const fn name(&self) -> &'static str {
        match self {
            Self::Request(_) => "request",
            Self::Body(_) => "body",
            Self::More(_) => "more",
            Self::Dropped(_) => "dropped",
        }
    }

    /// What the message `name` says with `members`. None outside is where it
    /// is another's, and within where it does not read.
    pub(super) fn read(name: &str, members: Taken) -> Option<Option<Self>> {
        Some(match name {
            "request" => members.record().map(Self::Request),
            "body" => members.record().map(Self::Body),
            "more" => members.record().map(Self::More),
            "dropped" => members.one("id").map(Self::Dropped),
            _ => return None,
        })
    }
}

impl Told {
    pub(crate) const fn name(&self) -> &'static str {
        match self {
            Self::More(_) => "more",
            Self::Response(_) => "response",
            Self::Body(_) => "body",
            Self::Over(_) => "over",
        }
    }

    pub(super) fn read(name: &str, members: Taken) -> Option<Option<Self>> {
        Some(match name {
            "more" => members.record().map(Self::More),
            "response" => members.record().map(Self::Response),
            "body" => members.record().map(Self::Body),
            "over" => members.record().map(Self::Over),
            _ => return None,
        })
    }
}
