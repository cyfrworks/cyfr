// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Canonical JSON (RFC 8785): the bytes that are signed, hashed and bound.

use crate::json::{Hex, MAX_SAFE_INTEGER, Value, write_canonical_float, write_text};

/// A value with no canonical form: a number spelled as an integer past
/// 2^53, which no reader holds exactly. It is refused and never rounded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Inexact;

impl std::fmt::Display for Inexact {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the document holds an integer past 2^53")
    }
}

impl std::error::Error for Inexact {}

/// `value`'s canonical bytes.
pub fn canonical(value: &Value) -> Result<String, Inexact> {
    let mut out = String::new();
    write(value, &mut out)?;
    Ok(out)
}

fn write(value: &Value, out: &mut String) -> Result<(), Inexact> {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(value) => out.push_str(if *value { "true" } else { "false" }),
        Value::Integer(value) => {
            let exact = value
                .as_i64()
                .is_some_and(|value| value.unsigned_abs() <= MAX_SAFE_INTEGER);
            if !exact {
                return Err(Inexact);
            }
            out.push_str(value.as_str());
        }
        Value::Float(value) => {
            // From 2^53 to 10^21 ECMAScript spells a float as an integer's
            // digits, which read back as the integer refused above.
            let size = value.get().abs();
            if size > MAX_SAFE_INTEGER as f64 && size < 1e21 {
                return Err(Inexact);
            }
            write_canonical_float(*value, out);
        }
        Value::Text(text) => write_text(text, Hex::Lower, out),
        Value::List(items) => {
            out.push('[');
            for (index, item) in items.iter().enumerate() {
                if index > 0 {
                    out.push(',');
                }
                write(item, out)?;
            }
            out.push(']');
        }
        Value::Object(members) => {
            // By UTF-16 code units, which is not the order of the bytes for
            // a name past the Basic Multilingual Plane.
            let mut ordered: Vec<_> = members.iter().collect();
            ordered.sort_by(|(a, _), (b, _)| a.encode_utf16().cmp(b.encode_utf16()));
            out.push('{');
            for (index, (name, value)) in ordered.into_iter().enumerate() {
                if index > 0 {
                    out.push(',');
                }
                write_text(name, Hex::Lower, out);
                out.push(':');
                write(value, out)?;
            }
            out.push('}');
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::json::{Float, read};

    fn canonical_of(text: &str) -> Result<String, Inexact> {
        canonical(&read(text.as_bytes()).unwrap())
    }

    #[test]
    fn the_examples_of_rfc_8785() {
        // §3.2.2 and §3.2.3's sample.
        let sample = r#"{
            "numbers": [333333333.33333329, 1E30, 4.50, 2e-3, 0.000000000000000000000000001],
            "string": "\u20ac$\u000F\u000aA'\u0042\u0022\u005c\\\"\/",
            "literals": [null, true, false]
        }"#;
        assert_eq!(
            canonical_of(sample).unwrap(),
            concat!(
                r#"{"literals":[null,true,false],"#,
                r#""numbers":[333333333.3333333,1e+30,4.5,0.002,1e-27],"#,
                r#""string":"€$\u000f\nA'B\"\\\\\"/"}"#
            )
        );
        // §3.2.3's order of names.
        let names =
            r#"{"\u20ac":1,"\r":2,"\ufb33":3,"1":4,"\ud83d\ude00":5,"\u0080":6,"\u00f6":7}"#;
        assert_eq!(
            canonical_of(names).unwrap(),
            "{\"\\r\":2,\"1\":4,\"\u{80}\":6,\"ö\":7,\"€\":1,\"😀\":5,\"\u{fb33}\":3}"
        );
    }

    #[test]
    fn numbers_are_written_as_ecmascript_writes_them() {
        // Appendix B's samples, by their bits.
        for (bits, text) in [
            (0x0000000000000000, "0"),
            (0x8000000000000000, "0"),
            (0x0000000000000001, "5e-324"),
            (0x7fefffffffffffff, "1.7976931348623157e+308"),
            (0x4340000000000000, "9007199254740992"),
            (0x4430000000000000, "295147905179352830000"),
            (0x44b52d02c7e14af5, "9.999999999999997e+22"),
            (0x444b1ae4d6e2ef50, "1e+21"),
            (0x3eb0c6f7a0b5ed8d, "0.000001"),
            (0x3eb0c6f7a0b5ed8c, "9.999999999999997e-7"),
            (0x41b3de4355555553, "333333333.3333332"),
            (0xbecbf647612f3696, "-0.0000033333333333333333"),
        ] {
            let mut out = String::new();
            write_canonical_float(Float::new(f64::from_bits(bits)).unwrap(), &mut out);
            assert_eq!(out, text, "{bits:x}");
        }
    }

    #[test]
    fn an_integer_past_2_53_is_refused() {
        assert_eq!(
            canonical_of("9007199254740991").unwrap(),
            "9007199254740991"
        );
        assert_eq!(
            canonical_of("-9007199254740991").unwrap(),
            "-9007199254740991"
        );
        assert_eq!(canonical_of("[9007199254740992]"), Err(Inexact));
    }

    #[test]
    fn a_float_spelled_as_an_integer_past_2_53_is_refused_as_that_integer_is() {
        let canonical_float = |value: f64| canonical(&Value::Float(Float::new(value).unwrap()));
        for (value, written) in [
            (9_007_199_254_740_991.0, Ok("9007199254740991")),
            (-9_007_199_254_740_991.0, Ok("-9007199254740991")),
            (9_007_199_254_740_992.0, Err(Inexact)),
            (-9_007_199_254_740_992.0, Err(Inexact)),
            (1e20, Err(Inexact)),
            (999_999_999_999_999_900_000.0, Err(Inexact)),
            // From here on its exponent is written, and it reads back a
            // float.
            (1e21, Ok("1e+21")),
            (-1e300, Ok("-1e+300")),
        ] {
            assert_eq!(
                canonical_float(value),
                written.map(str::to_owned),
                "{value}"
            );
        }
        // What is written reads back to the same bytes.
        for written in ["9007199254740991", "1e+21", "4.5", "0"] {
            assert_eq!(canonical_of(written), Ok(written.to_owned()));
        }
    }
}
