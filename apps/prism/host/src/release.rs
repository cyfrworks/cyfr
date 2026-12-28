// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which release this app is. A home that does not agree with it says its
//! own, and the two say which of them is to be updated.

use semver::Version;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Multiline {
    None,
    Basic,
    Literal,
}

/// Advances multiline-string state across a single TOML line, ignoring comments
/// and single-line strings.
fn scan_multiline(line: &str, mut state: Multiline) -> Multiline {
    let bytes = line.as_bytes();
    let mut at = 0;
    while at < bytes.len() {
        match state {
            Multiline::Basic => {
                if bytes[at] == b'\\' {
                    at += 2;
                } else if bytes[at..].starts_with(b"\"\"\"") {
                    let mut quotes = 3;
                    while quotes < 5 && bytes.get(at + quotes) == Some(&b'"') {
                        quotes += 1;
                    }
                    at += quotes;
                    state = Multiline::None;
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
                    state = Multiline::None;
                } else {
                    at += 1;
                }
            }
            Multiline::None => match bytes[at] {
                b'#' => break,
                b'"' if bytes[at..].starts_with(b"\"\"\"") => {
                    at += 3;
                    state = Multiline::Basic;
                }
                b'\'' if bytes[at..].starts_with(b"'''") => {
                    at += 3;
                    state = Multiline::Literal;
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
                _ => at += 1,
            },
        }
    }
    state
}

/// Parses a TOML table header line (`[a.b]`, not `[[a.b]]`) and returns whether
/// it names `[workspace.package]`.
fn is_workspace_package_header(line: &str) -> Option<bool> {
    let rest = line.strip_prefix('[')?;
    if rest.starts_with('[') {
        return Some(false);
    }
    let body = rest.split('#').next()?.trim();
    let table = body.strip_suffix(']')?.trim();
    let mut parts = table.split('.').map(|segment| {
        let trimmed = segment.trim();
        trimmed
            .strip_prefix('"')
            .and_then(|s| s.strip_suffix('"'))
            .or_else(|| {
                trimmed
                    .strip_prefix('\'')
                    .and_then(|s| s.strip_suffix('\''))
            })
            .unwrap_or(trimmed)
    });
    Some(
        parts.next() == Some("workspace")
            && parts.next() == Some("package")
            && parts.next().is_none(),
    )
}

/// Extracts a single-line TOML basic (`"..."`) or literal (`'...'`) string value.
fn parse_string_value(value: &str) -> Option<&str> {
    let trimmed = value.trim();
    let (quote, rest) = if let Some(r) = trimmed.strip_prefix('"') {
        if r.starts_with("\"\"") {
            return None;
        }
        ('"', r)
    } else {
        let r = trimmed.strip_prefix('\'')?;
        if r.starts_with("''") {
            return None;
        }
        ('\'', r)
    };
    let (text, after) = rest.split_once(quote)?;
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
    let mut multiline = Multiline::None;
    for raw in cargo_toml.lines() {
        if multiline != Multiline::None {
            multiline = scan_multiline(raw, multiline);
            continue;
        }
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some(matched) = is_workspace_package_header(line) {
            in_workspace_package = matched;
            continue;
        }
        if in_workspace_package
            && let Some((key, value)) = line.split_once('=')
            && key.trim() == "version"
        {
            return parse_string_value(value)
                .and_then(|version| Version::parse(version).ok())
                .filter(is_one);
        }
        multiline = scan_multiline(line, Multiline::None);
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
        // Fake headers inside multiline basic or literal strings are ignored.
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
# \"\"\" comment must not open multiline

[workspace.package]
version = \"0.6.0-alpha.25\"
";
        assert_eq!(
            declared(spoofed).map(|it| it.to_string()).as_deref(),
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
