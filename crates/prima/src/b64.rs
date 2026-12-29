// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Base64, both alphabets.
//!
//! `decode_url`, `decode_url_slice` and `decode` refuse what does not re-encode
//! to itself.
//! `decode_url_carried` and `decode_carried` read as the carried Locus wires
//! do (`wire_json.json`): bits past the last byte ignored, and the URL
//! alphabet padded or not.

use base64::Engine as _;
use base64::alphabet::{self, Alphabet};
use base64::engine::general_purpose::{GeneralPurpose, STANDARD, URL_SAFE_NO_PAD};
use base64::engine::{DecodePaddingMode, GeneralPurposeConfig};

const CARRIED_URL: GeneralPurpose = carried(&alphabet::URL_SAFE, DecodePaddingMode::RequireNone);
const CARRIED_URL_PADDED: GeneralPurpose =
    carried(&alphabet::URL_SAFE, DecodePaddingMode::RequireCanonical);
const CARRIED: GeneralPurpose = carried(&alphabet::STANDARD, DecodePaddingMode::RequireCanonical);

const fn carried(alphabet: &Alphabet, padding: DecodePaddingMode) -> GeneralPurpose {
    let config = GeneralPurposeConfig::new()
        .with_decode_allow_trailing_bits(true)
        .with_decode_padding_mode(padding);
    GeneralPurpose::new(alphabet, config)
}

/// `bytes` in the URL alphabet, unpadded.
pub fn encode_url(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

/// The bytes unpadded `text` spells in the URL alphabet.
pub fn decode_url(text: &str) -> Option<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(text).ok()
}

/// The bytes unpadded `text` spells in the URL alphabet, written into `out`,
/// and how many they are. `out` may have to be up to 3 bytes longer than they
/// are, or none is written. Where `text` is refused, what was read before that
/// stays in `out`: whoever reads a secret wipes it either way.
pub fn decode_url_slice(text: &str, out: &mut [u8]) -> Option<usize> {
    URL_SAFE_NO_PAD.decode_slice(text, out).ok()
}

/// The bytes `text` spells as a carried Locus wire reads it.
pub fn decode_url_carried(text: &str) -> Option<Vec<u8>> {
    let engine = if text.ends_with('=') {
        &CARRIED_URL_PADDED
    } else {
        &CARRIED_URL
    };
    engine.decode(text).ok()
}

/// `bytes` in the standard alphabet, padded.
pub fn encode(bytes: &[u8]) -> String {
    STANDARD.encode(bytes)
}

/// `bytes` in the standard alphabet, padded, at the end of `out`.
pub fn encode_into(bytes: &[u8], out: &mut String) {
    STANDARD.encode_string(bytes, out);
}

/// The characters `bytes` bytes take in the standard alphabet, padded.
pub const fn encoded_len(bytes: usize) -> usize {
    bytes.div_ceil(3) * 4
}

/// `bytes` in the standard alphabet, padded, written into `out`, which is
/// `encoded_len` of them long.
pub fn encode_slice(bytes: &[u8], out: &mut [u8]) {
    let written = STANDARD.encode_slice(bytes, out);
    assert_eq!(
        written.ok(),
        Some(encoded_len(bytes.len())),
        "room for the text"
    );
}

/// The bytes padded `text` spells in the standard alphabet.
pub fn decode(text: &str) -> Option<Vec<u8>> {
    STANDARD.decode(text).ok()
}

/// The bytes padded `text` spells in the standard alphabet, written into
/// `out`, and how many they are: none where `out` is shorter than they are.
pub fn decode_slice(text: &str, out: &mut [u8]) -> Option<usize> {
    STANDARD.decode_slice(text, out).ok()
}

/// The bytes padded `text` spells in the standard alphabet as a carried
/// Locus wire reads it.
pub fn decode_carried(text: &str) -> Option<Vec<u8>> {
    CARRIED.decode(text).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{hex, vectors};

    #[test]
    fn wire_json_base64url() {
        for case in vectors("wire_json").cases("base64url") {
            let text = case["text"].as_str().unwrap();
            let bytes = decode_url_carried(text).map(|bytes| hex(&bytes));
            assert_eq!(bytes.as_deref(), case["bytes_hex"].as_str(), "{text}");
        }
    }

    #[test]
    fn wire_json_base64() {
        for case in vectors("wire_json").cases("base64") {
            let text = case["text"].as_str().unwrap();
            let bytes = decode_carried(text).map(|bytes| hex(&bytes));
            assert_eq!(bytes.as_deref(), case["bytes_hex"].as_str(), "{text}");
        }
    }

    #[test]
    fn one_text_for_one_value() {
        for text in ["YR", "YQ==", "YQ=", "+/8"] {
            assert_eq!(decode_url(text), None, "{text}");
        }
        for text in ["YR==", "YQ", "YQ=", "-_8="] {
            assert_eq!(decode(text), None, "{text}");
        }
        assert_eq!(decode("+/8="), Some(vec![0xfb, 0xff]));
        assert_eq!(decode_url("-_8"), Some(vec![0xfb, 0xff]));
        assert_eq!(encode_url(&[0xfb, 0xff]), "-_8");
    }

    #[test]
    fn a_slice_is_given_a_text_and_gives_back_what_it_spells() {
        for length in 0..=33 {
            let bytes: Vec<u8> = (1..=length).collect();
            let mut text = vec![0; encoded_len(bytes.len())];
            encode_slice(&bytes, &mut text);
            let text = String::from_utf8(text).unwrap();
            assert_eq!(text, encode(&bytes));
            let mut after = "it is ".to_owned();
            encode_into(&bytes, &mut after);
            assert_eq!(after.strip_prefix("it is "), Some(text.as_str()));
            let mut out = vec![0; bytes.len()];
            assert_eq!(decode_slice(&text, &mut out), Some(bytes.len()));
            assert_eq!(out, bytes);
        }
        for text in ["YR==", "YQ", "-_8="] {
            assert_eq!(decode_slice(text, &mut [0; 3]), None, "{text}");
        }
        assert_eq!(decode_slice("YWJj", &mut [0; 2]), None);
    }

    #[test]
    fn a_slice_is_given_what_a_text_spells_and_no_other_text_is_read() {
        for length in 0..=33 {
            let bytes: Vec<u8> = (1..=length).collect();
            let mut out = [0; 36];
            let read = decode_url_slice(&encode_url(&bytes), &mut out);
            assert_eq!(read, Some(bytes.len()));
            assert_eq!(out[..bytes.len()], bytes);
            assert!(out[bytes.len()..].iter().all(|byte| *byte == 0));
        }
        for text in ["YR", "YQ==", "YQ=", "+/8", "Y"] {
            assert_eq!(decode_url_slice(text, &mut [0; 36]), None, "{text}");
        }
        // What does not fit writes nothing, and what is refused at its end has
        // written what stands before that.
        let whole = encode_url(&[7; 32]);
        let mut out = [0; 16];
        assert_eq!((decode_url_slice(&whole, &mut out), out), (None, [0; 16]));
        let mut out = [0; 36];
        let broken = format!("{}!", &whole[..42]);
        assert_eq!(decode_url_slice(&broken, &mut out), None);
        assert_eq!(out[..24], [7; 24]);
    }
}
