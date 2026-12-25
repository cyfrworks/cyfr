// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Base64, both alphabets.
//!
//! `decode_url` and `decode` refuse what does not re-encode to itself.
//! `decode_url_carried` reads as the carried Locus wires do
//! (`wire_json.json`): padded or not, bits past the last byte ignored.

use base64::Engine as _;
use base64::alphabet;
use base64::engine::general_purpose::{GeneralPurpose, STANDARD, URL_SAFE_NO_PAD};
use base64::engine::{DecodePaddingMode, GeneralPurposeConfig};

const CARRIED: GeneralPurpose = carried(DecodePaddingMode::RequireNone);
const CARRIED_PADDED: GeneralPurpose = carried(DecodePaddingMode::RequireCanonical);

const fn carried(padding: DecodePaddingMode) -> GeneralPurpose {
    let config = GeneralPurposeConfig::new()
        .with_decode_allow_trailing_bits(true)
        .with_decode_padding_mode(padding);
    GeneralPurpose::new(&alphabet::URL_SAFE, config)
}

/// `bytes` in the URL alphabet, unpadded.
pub fn encode_url(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

/// The bytes unpadded `text` spells in the URL alphabet.
pub fn decode_url(text: &str) -> Option<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(text).ok()
}

/// The bytes `text` spells as a carried Locus wire reads it.
pub fn decode_url_carried(text: &str) -> Option<Vec<u8>> {
    let engine = if text.ends_with('=') {
        &CARRIED_PADDED
    } else {
        &CARRIED
    };
    engine.decode(text).ok()
}

/// `bytes` in the standard alphabet, padded.
pub fn encode(bytes: &[u8]) -> String {
    STANDARD.encode(bytes)
}

/// The bytes padded `text` spells in the standard alphabet.
pub fn decode(text: &str) -> Option<Vec<u8>> {
    STANDARD.decode(text).ok()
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
            let read = decode(text);
            // The carried reader ignores bits past the last byte. This one
            // refuses them, and takes every text that re-encodes to itself.
            match case["bytes_hex"].as_str() {
                Some(bytes) if read.is_some() => {
                    assert_eq!(hex(&read.unwrap()), bytes, "{text}");
                }
                Some(_) => assert_eq!(text, "YR==", "refused for its trailing bits alone"),
                None => assert_eq!(read, None, "{text}"),
            }
        }
    }

    #[test]
    fn one_text_for_one_value() {
        for text in ["YR", "YQ==", "YQ=", "+/8"] {
            assert_eq!(decode_url(text), None, "{text}");
        }
        assert_eq!(decode_url("-_8"), Some(vec![0xfb, 0xff]));
        assert_eq!(encode_url(&[0xfb, 0xff]), "-_8");
    }
}
