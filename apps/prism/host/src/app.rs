// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the app is called by a system.

/// The app's one name to every system: its package's, its entry's, its folders',
/// its links', its notices' and its key's. `tauri.conf.json` says it, and every
/// part of the app that is built reads it from there.
pub const NAME: &str = named(include_str!("../../shell/tauri.conf.json"));

/// What `conf` names the app, as it is compiled.
const fn named(conf: &str) -> &str {
    const SAYS: &[u8] = b"\"identifier\": \"";
    let mut rest = conf.as_bytes();
    while !begins(rest, SAYS) {
        rest = rest.split_first().expect("the app has an identifier").1;
    }
    let (mut name, mut end) = (rest.split_at(SAYS.len()).1, 0);
    while name[end] != b'"' {
        end += 1;
    }
    name = name.split_at(end).0;
    match str::from_utf8(name) {
        Ok(name) => name,
        Err(_) => panic!("the app's identifier is text"),
    }
}

const fn begins(text: &[u8], with: &[u8]) -> bool {
    let mut at = 0;
    while at < with.len() {
        if at == text.len() || text[at] != with[at] {
            return false;
        }
        at += 1;
    }
    true
}

#[cfg(test)]
mod tests {
    use super::NAME;

    /// A scheme, a folder, an id of a Mac's and of Windows', and a name on D-Bus
    /// and for polkit: what each of them allows, all at once. A Mac takes a folder
    /// whose name ends in `.app` for a program.
    #[test]
    fn it_is_a_name_that_every_system_takes() {
        let conf = include_str!("../../shell/tauri.conf.json");
        let conf: serde_json::Value = serde_json::from_str(conf).unwrap();
        assert_eq!(conf["identifier"], NAME);
        let parts: Vec<&str> = NAME.split('.').collect();
        assert!((3..=4).contains(&parts.len()) && NAME.len() <= 64, "{NAME}");
        assert_ne!(parts.last(), Some(&"app"), "{NAME}");
        for part in parts {
            assert!(part.starts_with(|it: char| it.is_ascii_lowercase()));
            assert!(
                part.bytes()
                    .all(|it| it.is_ascii_lowercase() || it.is_ascii_digit())
            );
        }
    }
}
