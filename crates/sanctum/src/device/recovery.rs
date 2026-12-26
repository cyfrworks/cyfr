// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-recovery-code/v1`: the one line a person keeps to get their
//! account back.
//!
//! `CYFR-` and 112 symbols in 14 groups of 8 spell 70 bytes in Crockford's
//! base32: the hash the account's identifier is, the recovery secret, and a
//! check of both.

use prima::b64;
use prima::digest::{Digest, encode_hex};
use prima::identity::Identifier;
use prima::secret::{Secret, eq_ct, from_wire};

/// What the check is computed under.
pub const PROTOCOL: &str = "cyfr-recovery-code/v1";

pub const SECRET_BYTES: usize = 32;

const PREFIX: &str = "CYFR";
const ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
const GROUP: usize = 8;
const HASH_BYTES: usize = 32;
const CHECK_BYTES: usize = 6;
const BYTES: usize = HASH_BYTES + SECRET_BYTES + CHECK_BYTES;
const SYMBOLS: usize = BYTES * 8 / 5;

/// The characters of a code as it is written, its hyphens among them.
const CHARS: usize = PREFIX.len() + SYMBOLS + SYMBOLS / GROUP;

/// Text that is no recovery code.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unread {
    /// It has not the form of one.
    NotACode,
    /// It has, and some symbol of it is not the one that was written.
    Typo,
}

impl Unread {
    pub const fn name(self) -> &'static str {
        match self {
            Self::NotACode => "not_a_code",
            Self::Typo => "typo",
        }
    }
}

/// What a recovery code spells.
pub struct Recovery {
    pub identifier: Identifier,
    pub secret: Secret<[u8; SECRET_BYTES]>,
}

impl std::fmt::Debug for Recovery {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a recovery code of {}", self.identifier)
    }
}

/// What catches a slip of whoever copied the code: the first bytes of
/// SHA-256 over the protocol, a zero byte, and the `spelled` hash and
/// secret.
fn check(spelled: &[u8]) -> [u8; CHECK_BYTES] {
    let mut message = [PROTOCOL.as_bytes(), &[0], spelled].concat();
    let digest = *Digest::of(&message).as_bytes();
    drop(from_wire(&mut message));
    let mut check = [0; CHECK_BYTES];
    check.copy_from_slice(&digest[..CHECK_BYTES]);
    check
}

/// The five bits `symbol` stands for: `O` is read as 0, and `I` and `L` as
/// 1.
fn bits(symbol: u8) -> Option<u8> {
    let symbol = match symbol {
        b'O' => b'0',
        b'I' | b'L' => b'1',
        other => other,
    };
    let at = ALPHABET.iter().position(|known| *known == symbol)?;
    u8::try_from(at).ok()
}

/// The bytes a code spells, unchecked, as a person copied it: in either
/// case, and with spaces, line ends and hyphens anywhere or nowhere.
fn spelled(text: &str) -> Option<[u8; BYTES]> {
    let mut symbols = text
        .bytes()
        .filter(|byte| !b" \t\n\r-".contains(byte))
        .map(|byte| byte.to_ascii_uppercase());
    if !PREFIX.bytes().all(|byte| symbols.next() == Some(byte)) {
        return None;
    }
    let mut bytes = [0_u8; BYTES];
    for at in 0..SYMBOLS {
        let value = u16::from(bits(symbols.next()?)?);
        // Five bits, from the `first` of their byte on, may end in the next.
        let (byte, first) = (at * 5 / 8, at * 5 % 8);
        let [high, low] = (value << (11 - first)).to_be_bytes();
        bytes[byte] |= high;
        if let Some(next) = bytes.get_mut(byte + 1) {
            *next |= low;
        }
    }
    symbols.next().is_none().then_some(bytes)
}

impl Recovery {
    /// The account and the secret `text` spells.
    pub fn read(text: &str) -> Result<Self, Unread> {
        let mut bytes = spelled(text).ok_or(Unread::NotACode)?;
        let (named, given) = bytes.split_at(HASH_BYTES + SECRET_BYTES);
        let is_whole = eq_ct(&check(named), given);
        let mut secret = [0; SECRET_BYTES];
        secret.copy_from_slice(&bytes[HASH_BYTES..HASH_BYTES + SECRET_BYTES]);
        let hash = encode_hex(&bytes[..HASH_BYTES]);
        let read = Self {
            identifier: Identifier::parse(&format!("{}_{hash}", Identifier::PREFIX))
                .ok_or(Unread::NotACode)?,
            secret: Secret::new(secret),
        };
        drop(from_wire(&mut secret));
        drop(from_wire(&mut bytes));
        if is_whole {
            Ok(read)
        } else {
            Err(Unread::Typo)
        }
    }
}

/// The code of `identifier` and `secret`, in the one form it is shown in.
pub fn compose(identifier: &Identifier, secret: &[u8; SECRET_BYTES]) -> Secret<String> {
    let mut bytes = [0_u8; BYTES];
    let hash = b64::decode_url(&identifier.user_id()).unwrap_or_default();
    for (byte, given) in bytes.iter_mut().zip(hash.iter().chain(secret)) {
        *byte = *given;
    }
    let checked = check(&bytes[..HASH_BYTES + SECRET_BYTES]);
    bytes[HASH_BYTES + SECRET_BYTES..].copy_from_slice(&checked);
    // Room for all of it: a text that grows leaves what it was behind.
    let mut code = String::with_capacity(CHARS);
    code.push_str(PREFIX);
    for at in 0..SYMBOLS {
        if at % GROUP == 0 {
            code.push('-');
        }
        let (byte, first) = (at * 5 / 8, at * 5 % 8);
        let next = bytes.get(byte + 1).copied().unwrap_or(0);
        let value = u16::from_be_bytes([bytes[byte], next]) >> (11 - first) & 31;
        code.push(char::from(ALPHABET[usize::from(value)]));
    }
    drop(from_wire(&mut bytes));
    Secret::new(code)
}
