// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Keys derived from one root, and headers signed with them.
//!
//! A header is `v1 kind=<kind>`, each field as `name=value`, the body's hex
//! SHA-256 as `body=` and the MAC as `mac=`. The MAC is HMAC-SHA256 over
//! the canonical string: the label and the kind, each field's value in the
//! envelope's order, and the body's hash, one per line. Every value is 1 to
//! 256 bytes of printable ASCII without a space, and every integer at most
//! 2^53 − 1 in decimal, so no string splits two ways.

use hmac::{Hmac, KeyInit as _, Mac as _};
use sha2::Sha256;

use crate::b64;
use crate::digest::{Digest, decode_hex};
use crate::json::MAX_SAFE_INTEGER;
use crate::secret::{Secret, eq_ct};

/// A 32-byte key.
pub type Key = Secret<[u8; 32]>;

/// The most bytes one field's value spans.
pub const MAX_VALUE_BYTES: usize = 256;

/// How far a header's `ts` may be from the verifier's clock, either way.
pub const WINDOW_MS: u64 = 30_000;

/// The key 64 lowercase or uppercase hexadecimal digits spell.
pub fn key_from_hex(text: &Secret<String>) -> Option<Key> {
    let lower = Secret::new(text.expose_secret().to_ascii_lowercase());
    decode_hex(lower.expose_secret()).map(Secret::new)
}

/// One value a key, a header or a seal is bound to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Field<'a> {
    Text(&'a str),
    Integer(u64),
}

/// A value no header can carry, by its place among the fields.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidField(pub usize);

/// Whether `text` is 1 to 256 bytes of printable ASCII without a space.
pub fn is_value(text: &str) -> bool {
    (1..=MAX_VALUE_BYTES).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_graphic())
}

/// `label` and then each value, one per line.
pub(crate) fn lines(label: &str, fields: &[Field<'_>]) -> Result<String, InvalidField> {
    let mut out = label.to_owned();
    for (index, field) in fields.iter().enumerate() {
        out.push('\n');
        match field {
            Field::Text(text) if is_value(text) => out.push_str(text),
            Field::Integer(value) if *value <= MAX_SAFE_INTEGER => {
                out.push_str(&value.to_string());
            }
            Field::Text(_) | Field::Integer(_) => return Err(InvalidField(index)),
        }
    }
    Ok(out)
}

fn hmac(key: &Key, message: &[u8]) -> [u8; 32] {
    let mut mac = Hmac::<Sha256>::new_from_slice(key.expose_secret())
        .expect("HMAC takes a key of any length");
    mac.update(message);
    mac.finalize().into_bytes().into()
}

/// The key `label` and `fields` name under `key`.
pub fn derive(key: &Key, label: &str, fields: &[Field<'_>]) -> Result<Key, InvalidField> {
    Ok(Secret::new(hmac(key, lines(label, fields)?.as_bytes())))
}

/// The base64url MAC of `message` under `key`.
pub(crate) fn tag(key: &Key, message: &[u8]) -> String {
    b64::encode_url(&hmac(key, message))
}

/// Whether a field is written as text or as an integer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FieldType {
    Text,
    Integer,
}

/// One kind of header.
#[derive(Debug)]
pub struct Envelope {
    pub label: &'static str,
    pub kind: &'static str,
    pub fields: &'static [(&'static str, FieldType)],
}

/// Why a header does not verify, in the order it is decided.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unverified {
    /// Its first token is a version other than `v1`.
    UnknownVersion,
    Malformed,
    /// Its `ts` is more than `WINDOW_MS` from now.
    OutsideWindow,
    BadMac,
}

impl Unverified {
    pub const fn name(self) -> &'static str {
        match self {
            Self::UnknownVersion => "unknown_version",
            Self::Malformed => "malformed",
            Self::OutsideWindow => "outside_window",
            Self::BadMac => "bad_mac",
        }
    }
}

/// A header of its envelope's grammar whose MAC is not checked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Unchecked {
    /// Each field's value, in the envelope's order.
    values: Vec<String>,
    body: Digest,
    mac: String,
}

impl Unchecked {
    pub fn text(&self, index: usize) -> &str {
        &self.values[index]
    }

    /// The integer at `index`, which the grammar held to one.
    pub fn integer(&self, index: usize) -> u64 {
        self.values[index].parse().unwrap_or_default()
    }

    /// The hash the header names as its body's.
    pub fn body(&self) -> Digest {
        self.body
    }
}

impl Envelope {
    /// The header over `body` with `values`, one for each field.
    pub fn sign(
        &self,
        key: &Key,
        values: &[Field<'_>],
        body: &[u8],
    ) -> Result<String, InvalidField> {
        debug_assert_eq!(values.len(), self.fields.len());
        let body = Digest::of(body).hex();
        let canonical = self.canonical(values, &body)?;
        let mut out = format!("v1 kind={}", self.kind);
        for ((name, _), value) in self.fields.iter().zip(values) {
            match value {
                Field::Text(text) => out.push_str(&format!(" {name}={text}")),
                Field::Integer(value) => out.push_str(&format!(" {name}={value}")),
            }
        }
        out.push_str(&format!(
            " body={body} mac={}",
            tag(key, canonical.as_bytes())
        ));
        Ok(out)
    }

    /// The string a header's MAC covers.
    pub fn canonical(&self, values: &[Field<'_>], body_hex: &str) -> Result<String, InvalidField> {
        let mut out = lines(&format!("{}/{}", self.label, self.kind), values)?;
        out.push('\n');
        out.push_str(body_hex);
        Ok(out)
    }

    /// Reads a header by its grammar: `v1`, then the kind, every field, the
    /// body's hash and the MAC, each once and in any order.
    pub fn parse(&self, header: &str) -> Result<Unchecked, Unverified> {
        let mut tokens = header.split(' ');
        match tokens.next() {
            Some("v1") => {}
            Some(token) if is_version(token) => return Err(Unverified::UnknownVersion),
            _ => return Err(Unverified::Malformed),
        }
        let mut kind = None;
        let mut body = None;
        let mut mac = None;
        let mut values: Vec<Option<&str>> = vec![None; self.fields.len()];
        for token in tokens {
            let (name, value) = token.split_once('=').ok_or(Unverified::Malformed)?;
            let slot = match name {
                "kind" => &mut kind,
                "body" => &mut body,
                "mac" => &mut mac,
                _ => self
                    .fields
                    .iter()
                    .position(|(field, _)| *field == name)
                    .map(|index| &mut values[index])
                    .ok_or(Unverified::Malformed)?,
            };
            if !is_value(value) || slot.replace(value).is_some() {
                return Err(Unverified::Malformed);
            }
        }
        if kind != Some(self.kind) {
            return Err(Unverified::Malformed);
        }
        let values = self
            .fields
            .iter()
            .zip(values)
            .map(|((_, kind), value)| match kind {
                FieldType::Text => value.map(str::to_owned),
                FieldType::Integer => value.filter(|value| is_integer(value)).map(str::to_owned),
            })
            .collect::<Option<Vec<_>>>()
            .ok_or(Unverified::Malformed)?;
        let body = body
            .and_then(|hex| Digest::parse(&format!("sha256:{hex}")).ok())
            .ok_or(Unverified::Malformed)?;
        // A MAC is 43 characters of the URL alphabet.
        let mac = mac
            .filter(|mac| b64::decode_url_carried(mac).is_some_and(|bytes| bytes.len() == 32))
            .ok_or(Unverified::Malformed)?
            .to_owned();
        Ok(Unchecked { values, body, mac })
    }

    /// Whether `ts` is within the window of `now`, and then whether the MAC
    /// is `key`'s over what the header says.
    pub fn verify(
        &self,
        key: &Key,
        header: &Unchecked,
        ts: u64,
        now: u64,
    ) -> Result<(), Unverified> {
        self.within_window(ts, now)?;
        let fields: Vec<Field<'_>> = self
            .fields
            .iter()
            .enumerate()
            .map(|(index, (_, kind))| match kind {
                FieldType::Text => Field::Text(header.text(index)),
                FieldType::Integer => Field::Integer(header.integer(index)),
            })
            .collect();
        let canonical = self
            .canonical(&fields, &header.body.hex())
            .map_err(|_| Unverified::Malformed)?;
        if eq_ct(
            tag(key, canonical.as_bytes()).as_bytes(),
            header.mac.as_bytes(),
        ) {
            Ok(())
        } else {
            Err(Unverified::BadMac)
        }
    }

    fn within_window(&self, ts: u64, now: u64) -> Result<(), Unverified> {
        if ts.abs_diff(now) > WINDOW_MS {
            Err(Unverified::OutsideWindow)
        } else {
            Ok(())
        }
    }
}

fn is_version(token: &str) -> bool {
    token.strip_prefix('v').is_some_and(is_decimal)
}

/// Digits without a leading zero.
fn is_decimal(text: &str) -> bool {
    !text.is_empty()
        && text.bytes().all(|b| b.is_ascii_digit())
        && (text == "0" || !text.starts_with('0'))
}

/// Decimal, up to 2^53 − 1.
fn is_integer(text: &str) -> bool {
    is_decimal(text)
        && text
            .parse::<u64>()
            .is_ok_and(|value| value <= MAX_SAFE_INTEGER)
}
