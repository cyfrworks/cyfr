// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which release this app is. A home that does not agree with it says its
//! own, and the two say which of them is to be updated.

use semver::Version;

#[derive(Clone, Copy, Default, PartialEq, Eq)]
enum Multiline {
    #[default]
    None,
    Basic,
    Literal,
}

#[derive(Clone, Copy, Default)]
struct Scan {
    multiline: Multiline,
    depth: usize,
}

/// Advances multiline-string and bracket/brace nesting state across a TOML line,
/// ignoring comments and single-line strings.
fn scan_line(line: &str, mut scan: Scan) -> Scan {
    let bytes = line.as_bytes();
    let mut at = 0;
    while at < bytes.len() {
        match scan.multiline {
            Multiline::Basic => {
                if bytes[at] == b'\\' {
                    at += 2;
                } else if bytes[at..].starts_with(b"\"\"\"") {
                    let mut quotes = 3;
                    while quotes < 5 && bytes.get(at + quotes) == Some(&b'"') {
                        quotes += 1;
                    }
                    at += quotes;
                    scan.multiline = Multiline::None;
                } else {
                    at += 1;
                }
            }
            Multiline::Literal => {
                if bytes[at..].starts_with(b"'''") {
                    let mut quotes = 3;
                    while quotes < 5 && bytes.get(at + quotes) == Some(&b'\'') {
                        quotes += 1;
                    }
                    at += quotes;
                    scan.multiline = Multiline::None;
                } else {
                    at += 1;
                }
            }
            Multiline::None => match bytes[at] {
                b'#' => break,
                b'"' if bytes[at..].starts_with(b"\"\"\"") => {
                    at += 3;
                    scan.multiline = Multiline::Basic;
                }
                b'\'' if bytes[at..].starts_with(b"'''") => {
                    at += 3;
                    scan.multiline = Multiline::Literal;
                }
                b'"' => {
                    at += 1;
                    while at < bytes.len() {
                        if bytes[at] == b'\\' {
                            at += 2;
                        } else if bytes[at] == b'"' {
                            at += 1;
                            break;
                        } else {
                            at += 1;
                        }
                    }
                }
                b'\'' => {
                    at += 1;
                    while at < bytes.len() && bytes[at] != b'\'' {
                        at += 1;
                    }
                    at += usize::from(at < bytes.len());
                }
                b'[' | b'{' => {
                    scan.depth += 1;
                    at += 1;
                }
                b']' | b'}' => {
                    scan.depth = scan.depth.saturating_sub(1);
                    at += 1;
                }
                _ => at += 1,
            },
        }
    }
    scan
}

/// Reads a single-line TOML basic string starting at its opening `"`, decoding
/// TOML escape sequences and returning `(decoded, next_byte_index)`.
fn read_basic_string(line: &str, start: usize) -> Option<(String, usize)> {
    let bytes = line.as_bytes();
    if bytes.get(start) != Some(&b'"') || bytes[start..].starts_with(b"\"\"\"") {
        return None;
    }
    let mut at = start + 1;
    let mut out = String::new();
    while at < bytes.len() {
        match bytes[at] {
            b'"' => return Some((out, at + 1)),
            b'\\' => {
                at += 1;
                let escaped = match *bytes.get(at)? {
                    b'"' => {
                        at += 1;
                        '"'
                    }
                    b'\\' => {
                        at += 1;
                        '\\'
                    }
                    b'b' => {
                        at += 1;
                        '\u{0008}'
                    }
                    b'e' => {
                        at += 1;
                        '\u{001B}'
                    }
                    b'f' => {
                        at += 1;
                        '\u{000C}'
                    }
                    b'n' => {
                        at += 1;
                        '\n'
                    }
                    b'r' => {
                        at += 1;
                        '\r'
                    }
                    b't' => {
                        at += 1;
                        '\t'
                    }
                    b'x' | b'u' | b'U' => {
                        let digits = match bytes[at] {
                            b'x' => 2,
                            b'u' => 4,
                            _ => 8,
                        };
                        at += 1;
                        let hex = line.get(at..at + digits)?;
                        if !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
                            return None;
                        }
                        let scalar = u32::from_str_radix(hex, 16).ok()?;
                        at += digits;
                        char::from_u32(scalar)?
                    }
                    _ => return None,
                };
                out.push(escaped);
            }
            _ => {
                let ch = line[at..].chars().next()?;
                out.push(ch);
                at += ch.len_utf8();
            }
        }
    }
    None
}

/// Parses a TOML table (`[a.b]`) or array-of-tables (`[[a.b]]`) header line,
/// respecting quoted key segments (which may contain `#`, `.`, `]`, or escapes).
/// Returns `Some(true)` for `[workspace.package]`, `Some(false)` for any other
/// valid header, and `None` if `line` is not a table header.
fn parse_table_header(line: &str) -> Option<bool> {
    let bytes = line.as_bytes();
    if bytes.first() != Some(&b'[') {
        return None;
    }
    let array = bytes.get(1) == Some(&b'[');
    let mut at = if array { 2 } else { 1 };
    let mut segments: Vec<String> = Vec::new();
    let mut expect_segment = true;
    while at < bytes.len() {
        while at < bytes.len() && bytes[at].is_ascii_whitespace() {
            at += 1;
        }
        if !expect_segment {
            match bytes.get(at)? {
                b'.' => {
                    at += 1;
                    expect_segment = true;
                    continue;
                }
                b']' => {
                    at += 1;
                    if array {
                        if bytes.get(at) != Some(&b']') {
                            return None;
                        }
                        at += 1;
                    }
                    let tail = line[at..].trim();
                    if !tail.is_empty() && !tail.starts_with('#') {
                        return None;
                    }
                    return Some(
                        !array
                            && segments.len() == 2
                            && segments[0] == "workspace"
                            && segments[1] == "package",
                    );
                }
                _ => return None,
            }
        }
        let segment = match bytes.get(at)? {
            b'"' => {
                let (decoded, next) = read_basic_string(line, at)?;
                at = next;
                decoded
            }
            b'\'' => {
                if bytes[at..].starts_with(b"'''") {
                    return None;
                }
                at += 1;
                let start = at;
                while at < bytes.len() && bytes[at] != b'\'' {
                    at += 1;
                }
                if bytes.get(at) != Some(&b'\'') {
                    return None;
                }
                let out = line[start..at].to_owned();
                at += 1;
                out
            }
            _ => {
                let start = at;
                while at < bytes.len()
                    && (bytes[at].is_ascii_alphanumeric() || matches!(bytes[at], b'_' | b'-'))
                {
                    at += 1;
                }
                if at == start {
                    return None;
                }
                line[start..at].to_owned()
            }
        };
        segments.push(segment);
        expect_segment = false;
    }
    None
}

/// Extracts a single-line TOML basic (`"..."`) or literal (`'...'`) string value.
fn parse_string_value(value: &str) -> Option<String> {
    let trimmed = value.trim();
    let (text, after) = if trimmed.starts_with('"') {
        let (decoded, next) = read_basic_string(trimmed, 0)?;
        (decoded, &trimmed[next..])
    } else {
        let rest = trimmed.strip_prefix('\'')?;
        if rest.starts_with("''") {
            return None;
        }
        let (raw, after) = rest.split_once('\'')?;
        (raw.to_owned(), after)
    };
    let tail = after.trim();
    if !tail.is_empty() && !tail.starts_with('#') {
        return None;
    }
    Some(text)
}

/// The version a tree declares in its root `Cargo.toml` (`[workspace.package]`),
/// which is the one a release is tagged by. None where it declares no release.
pub fn declared(cargo_toml: &str) -> Option<Version> {
    let mut in_workspace_package = false;
    let mut scan = Scan::default();
    for raw in cargo_toml.lines() {
        if scan.multiline != Multiline::None || scan.depth > 0 {
            scan = scan_line(raw, scan);
            continue;
        }
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') {
            if let Some(matched) = parse_table_header(line) {
                in_workspace_package = matched;
                continue;
            }
            // At top-level depth 0, any unrecognized `[` line exits `[workspace.package]`
            // and still scans for multiline strings or brackets.
            in_workspace_package = false;
            scan = scan_line(line, scan);
            continue;
        }
        if in_workspace_package
            && let Some((key, value)) = line.split_once('=')
            && key.trim() == "version"
        {
            return parse_string_value(value)
                .and_then(|version| Version::parse(&version).ok())
                .filter(is_one);
        }
        scan = scan_line(line, scan);
    }
    None
}

/// Whether `version` is a release's: no build metadata, and not a crate's `0.0.0`.
pub(crate) fn is_one(version: &Version) -> bool {
    version.build.is_empty() && *version != Version::new(0, 0, 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_release_is_what_the_tree_declares() {
        let manifest = |version: &str| {
            format!(
                "[workspace]\nresolver = \"3\"\n\n[workspace.package]\nversion = \"{version}\"\nedition = \"2024\"\n"
            )
        };
        let read = |version: &str| declared(&manifest(version)).map(|it| it.to_string());
        assert_eq!(read("0.6.0-alpha.25").as_deref(), Some("0.6.0-alpha.25"));
        assert_eq!(
            declared("[workspace.package]\nversion = \"0.6.0-alpha.25\" # release\n")
                .map(|it| it.to_string())
                .as_deref(),
            Some("0.6.0-alpha.25")
        );
        assert_eq!(
            declared("[workspace . package]\nversion = '0.6.0-alpha.25'\n")
                .map(|it| it.to_string())
                .as_deref(),
            Some("0.6.0-alpha.25")
        );
        // Fake headers inside multiline strings or nested arrays are ignored.
        let spoofed = "\
[workspace.metadata]
note = \"\"\"
[workspace.package]
version = \"9.9.9\"
\"\"\"
other = '''
[workspace.package]
version = '8.8.8'
'''
nested = [
[[ \"\"\"
[workspace.package]
version = \"7.7.7\"
\"\"\" ]]
]
# \"\"\" comment must not open multiline

[workspace.package]
version = \"0.6.0-alpha.25\"
";
        assert_eq!(
            declared(spoofed).map(|it| it.to_string()).as_deref(),
            Some("0.6.0-alpha.25")
        );
        // Quoted table keys containing `#` close `[workspace.package]`.
        let quoted_hash_table = "\
[workspace.package]
edition = \"2024\"
[workspace.metadata.\"one#two\"]
version = \"9.9.9\"
";
        assert_eq!(declared(quoted_hash_table), None);
        // TOML 1.1 `\xHH` escapes work in quoted headers and version values.
        let hex_escaped_table = "\
[workspace.package]
edition = \"2024\"
[workspace.metadata.\"one\\x23two\"]
version = \"9.9.9\"
";
        assert_eq!(declared(hex_escaped_table), None);
        assert_eq!(
            declared("[workspace.package]\nversion = \"\\x30.6.0-alpha.25\"\n")
                .map(|it| it.to_string())
                .as_deref(),
            Some("0.6.0-alpha.25")
        );
        // Basic-string escapes in quoted table keys are decoded per TOML.
        let escaped_headers = "\
[\"wo\\rkspace\".package]
version = \"9.9.9\"
[\"\\u0077orkspace\".\"\\U00000070ackage\"]
version = \"\\u0030.6.0-alpha.25\"
";
        assert_eq!(
            declared(escaped_headers)
                .map(|it| it.to_string())
                .as_deref(),
            Some("0.6.0-alpha.25")
        );
        // Multiline inline table inside `[workspace.package]` does not match top-level `version`.
        let inline_table = "\
[workspace.package]
metadata = {
  version = \"9.9.9\"
}
version = \"0.6.0-alpha.25\"
";
        assert_eq!(
            declared(inline_table).map(|it| it.to_string()).as_deref(),
            Some("0.6.0-alpha.25")
        );
        assert_eq!(
            (
                read("0.0.0"),
                read("0.0.0+local"),
                read("0.6.0-alpha.25+local"),
                read("next"),
                declared(""),
                declared("[package]\nversion = \"0.6.0-alpha.25\"\n"),
                declared("[workspace.package]\nversion = 1\n"),
                declared(
                    "[workspace.package]\nedition = \"2024\"\n[package]\nversion = \"0.6.0-alpha.25\"\n"
                ),
            ),
            (None, None, None, None, None, None, None, None)
        );
    }
}
