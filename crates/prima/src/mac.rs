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
//!
//! Nothing of a key is left on the stack once a call returns
//! (`secret::leaving_nothing`).

use hmac::{Hmac, KeyInit as _, Mac as _};
use sha2::Sha256;
use zeroize::Zeroizing;

use crate::b64;
use crate::digest::{Digest, decode_hex_into, encode_hex};
use crate::json::MAX_SAFE_INTEGER;
use crate::secret::{Secret, eq_ct, leaving_nothing};

/// A 32-byte key.
pub type Key = Secret<[u8; 32]>;

/// The most bytes one field's value spans.
pub const MAX_VALUE_BYTES: usize = 256;

/// The digits of 2^53 − 1, the longest an integer is written in.
const MAX_INTEGER_BYTES: usize = 16;

/// A SHA-256 in hexadecimal, and a MAC in unpadded base64url.
const HASH_BYTES: usize = 64;
const MAC_BYTES: usize = 43;

/// How far a header's `ts` may be from the verifier's clock, either way.
pub const WINDOW_MS: u64 = 30_000;

/// The key 64 lowercase or uppercase hexadecimal digits spell.
pub fn key_from_hex(text: &Secret<String>) -> Option<Key> {
    let lower = Secret::new(text.expose_secret().to_ascii_lowercase());
    key_from_lower_hex(lower.expose_secret())
}

/// The key 64 lowercase hexadecimal digits spell, and no other text: how a
/// wire carries one.
pub fn key_from_lower_hex(text: &str) -> Option<Key> {
    Secret::written(|key: &mut [u8; 32]| decode_hex_into(text, key).ok_or(())).ok()
}

/// `key` as `key_from_lower_hex` reads it, cleared when it is dropped.
pub fn key_to_hex(key: &Key) -> Zeroizing<String> {
    Zeroizing::new(encode_hex(key.expose_secret()))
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

/// The HMAC-SHA256 of `message` under `key`, written into `mac`. The library
/// builds the key padded for each of its two hashes on the stack, and the key
/// is read back from either.
fn hmac(key: &Key, message: &[u8], mac: &mut [u8; 32]) {
    leaving_nothing(|| {
        let mut state = Hmac::<Sha256>::new_from_slice(key.expose_secret())
            .expect("HMAC takes a key of any length");
        state.update(message);
        mac.copy_from_slice(&state.finalize().into_bytes());
    });
}

/// The key `label` and `fields` name under `key`.
pub fn derive(key: &Key, label: &str, fields: &[Field<'_>]) -> Result<Key, InvalidField> {
    let message = lines(label, fields)?;
    Secret::written(|derived: &mut [u8; 32]| {
        hmac(key, message.as_bytes(), derived);
        Ok(())
    })
}

/// The base64url MAC of `message` under `key`.
pub(crate) fn tag(key: &Key, message: &[u8]) -> String {
    let mut mac = [0; 32];
    hmac(key, message, &mut mac);
    b64::encode_url(&mac)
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
pub struct Unchecked<'h> {
    /// Each field's value, in the envelope's order.
    values: Vec<Field<'h>>,
    body: Digest,
    mac: &'h str,
}

/// How many fields it has and never its MAC.
impl std::fmt::Debug for Unchecked<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "an unchecked header of {} fields", self.values.len())
    }
}

impl<'h> Unchecked<'h> {
    /// The text of the field at `index`, or malformed when its envelope has
    /// no such field or declares it an integer.
    pub fn text(&self, index: usize) -> Result<&'h str, Unverified> {
        match self.values.get(index) {
            Some(Field::Text(text)) => Ok(text),
            Some(Field::Integer(_)) | None => Err(Unverified::Malformed),
        }
    }

    /// The integer of the field at `index`, or malformed when its envelope
    /// has no such field or declares it a text.
    pub fn integer(&self, index: usize) -> Result<u64, Unverified> {
        match self.values.get(index) {
            Some(Field::Integer(value)) => Ok(*value),
            Some(Field::Text(_)) | None => Err(Unverified::Malformed),
        }
    }

    /// The hash the header names as its body's.
    pub fn body(&self) -> Digest {
        self.body
    }
}

impl Envelope {
    /// The most bytes a header of this kind spans: each field at its longest.
    pub const fn max_bytes(&self) -> usize {
        let mut bytes = "v1 kind= body= mac=".len() + self.kind.len() + HASH_BYTES + MAC_BYTES;
        let mut index = 0;
        while index < self.fields.len() {
            let (name, kind) = &self.fields[index];
            let value = match kind {
                FieldType::Text => MAX_VALUE_BYTES,
                FieldType::Integer => MAX_INTEGER_BYTES,
            };
            bytes += " =".len() + name.len() + value;
            index += 1;
        }
        bytes
    }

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
    pub fn parse<'h>(&self, header: &'h str) -> Result<Unchecked<'h>, Unverified> {
        let mut tokens = header.split(' ');
        match tokens.next() {
            Some("v1") => {}
            Some(token) if is_version(token) => return Err(Unverified::UnknownVersion),
            _ => return Err(Unverified::Malformed),
        }
        let mut kind = None;
        let mut body = None;
        let mut mac = None;
        let mut values: Vec<Option<&'h str>> = vec![None; self.fields.len()];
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
                    .and_then(|index| values.get_mut(index))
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
                FieldType::Text => value.map(Field::Text),
                FieldType::Integer => value.and_then(integer).map(Field::Integer),
            })
            .collect::<Option<Vec<_>>>()
            .ok_or(Unverified::Malformed)?;
        let body = body
            .and_then(|hex| Digest::parse(&format!("sha256:{hex}")).ok())
            .ok_or(Unverified::Malformed)?;
        // A MAC is 43 characters of the URL alphabet.
        let mac = mac
            .filter(|mac| b64::decode_url_carried(mac).is_some_and(|bytes| bytes.len() == 32))
            .ok_or(Unverified::Malformed)?;
        Ok(Unchecked { values, body, mac })
    }

    /// Whether `ts` is within the window of `now`, and then whether the MAC
    /// is `key`'s over what the header says.
    pub fn verify(
        &self,
        key: &Key,
        header: &Unchecked<'_>,
        ts: u64,
        now: u64,
    ) -> Result<(), Unverified> {
        self.within_window(ts, now)?;
        let canonical = self
            .canonical(&header.values, &header.body.hex())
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

/// The integer `text` spells in decimal, up to 2^53 − 1.
fn integer(text: &str) -> Option<u64> {
    is_decimal(text)
        .then(|| text.parse::<u64>().ok())
        .flatten()
        .filter(|value| *value <= MAX_SAFE_INTEGER)
}

#[cfg(test)]
mod tests {
    use super::*;

    const ENVELOPE: Envelope = Envelope {
        label: "test/v1",
        kind: "one",
        fields: &[("name", FieldType::Text), ("ts", FieldType::Integer)],
    };

    #[test]
    fn a_field_is_read_as_what_its_envelope_declares() {
        let key = Secret::new([7; 32]);
        let header = ENVELOPE
            .sign(&key, &[Field::Text("a"), Field::Integer(5)], b"body")
            .unwrap();
        let read = ENVELOPE.parse(&header).unwrap();
        assert_eq!((read.text(0), read.integer(1)), (Ok("a"), Ok(5)));
        for wrong in [read.text(1).err(), read.text(2).err()] {
            assert_eq!(wrong, Some(Unverified::Malformed));
        }
        for wrong in [read.integer(0).err(), read.integer(2).err()] {
            assert_eq!(wrong, Some(Unverified::Malformed));
        }
        assert_eq!(ENVELOPE.verify(&key, &read, 5, 5), Ok(()));
        assert!(!format!("{read:?}").contains(read.mac));
    }

    #[test]
    fn a_header_with_every_field_at_its_longest_is_as_long_as_one_may_be() {
        let longest = [
            Field::Text(&"a".repeat(MAX_VALUE_BYTES)),
            Field::Integer(MAX_SAFE_INTEGER),
        ];
        let header = ENVELOPE.sign(&Secret::new([7; 32]), &longest, b"").unwrap();
        assert_eq!(header.len(), ENVELOPE.max_bytes());
    }

    #[test]
    fn a_wires_key_is_spelled_one_way() {
        let lower = "0f".repeat(32);
        let key = key_from_lower_hex(&lower).unwrap();
        assert_eq!(key.expose_secret(), &[0x0f; 32]);
        assert_eq!(*key_to_hex(&key), lower);
        for refused in [&lower.to_uppercase(), &lower[1..], &lower[2..], ""] {
            assert!(key_from_lower_hex(refused).is_none(), "{refused}");
        }
        // A person may write one either way.
        let upper = Secret::new(lower.to_uppercase());
        assert!(key_from_hex(&upper).unwrap().eq_ct(&key));
    }
}
