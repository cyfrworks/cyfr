// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where a program asks its person to sign in, found in what it writes to
//! its terminal (`program_logins.json`).
//!
//! A program's own login says it in words made for a screen: an address
//! among colours, or a link whose address is not shown whole. It is read as
//! the terminal would show it and no further. What a program writes is its
//! own word: whoever is shown an address of it is shown whose it is, and
//! nothing opens one by itself.

use crate::core::Url;

/// The most bytes of one address.
const MAX_ADDRESS_BYTES: usize = 4 * 1024;

/// The most addresses one terminal is read for. A program that writes more
/// is about something else than a sign-in.
const MAX_ADDRESSES: usize = 32;

const ESCAPE: u8 = 0x1b;
const BELL: u8 = 0x07;

/// Where in what a terminal is written its reader is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum At {
    /// In what is shown.
    Text,
    /// Past an escape, whose next byte says what it begins.
    Escape,
    /// In the numbers of a control sequence, until the letter that ends it.
    Control,
    /// In a command to the terminal, until a bell or a string's end.
    Command,
    /// At what may be a string's end.
    CommandEscape,
    /// In a string that says nothing to anybody here, until its end.
    Ignored,
    IgnoredEscape,
}

/// Reads one terminal for the addresses a person may be asked to open. What
/// is written comes in pieces, cut anywhere.
#[derive(Debug)]
pub(crate) struct Logins {
    at: At,
    /// The word that is being shown, as far as it could be an address.
    word: Vec<u8>,
    /// The command that is being given.
    command: Vec<u8>,
    /// Whether what is shown is a link's own words. Its address is the one it
    /// names, whatever they say.
    in_link: bool,
    seen: Vec<String>,
}

impl Logins {
    pub(crate) fn new() -> Self {
        Self {
            at: At::Text,
            word: Vec::new(),
            command: Vec::new(),
            in_link: false,
            seen: Vec::new(),
        }
    }

    /// The addresses `written` completes, in the order they were written and
    /// each only the first time. An address is whole once something else
    /// follows it: until then it may still go on.
    pub(crate) fn reads(&mut self, written: &[u8]) -> Vec<String> {
        let known = self.seen.len();
        for byte in written {
            self.read(*byte);
        }
        self.seen[known..].to_vec()
    }

    fn read(&mut self, byte: u8) {
        self.at = match (self.at, byte) {
            (At::Text, ESCAPE) => At::Escape,
            (At::Text, byte) => {
                self.shows(byte);
                At::Text
            }
            (At::Escape, b'[') => At::Control,
            (At::Escape, b']') => {
                self.command.clear();
                At::Command
            }
            (At::Escape, b'P' | b'X' | b'^' | b'_') => At::Ignored,
            // One of more than two bytes ends at the first past these.
            (At::Escape, 0x20..=0x2f) => At::Escape,
            (At::Escape, _) => {
                self.word_ends();
                At::Text
            }
            (At::Control, 0x40..=0x7e) => {
                // A colour is no end of a word, and all else may move it.
                if byte != b'm' {
                    self.word_ends();
                }
                At::Text
            }
            (At::Control, _) => At::Control,
            (At::Command, BELL) | (At::CommandEscape, b'\\') => {
                self.commands();
                At::Text
            }
            (At::Command, ESCAPE) => At::CommandEscape,
            (At::Command, byte) => {
                if self.command.len() <= 2 * MAX_ADDRESS_BYTES {
                    self.command.push(byte);
                }
                At::Command
            }
            (At::Ignored, BELL) | (At::IgnoredEscape, b'\\') => At::Text,
            (At::Ignored, ESCAPE) => At::IgnoredEscape,
            (At::Ignored, _) => At::Ignored,
            // A string that is broken off, and what is begun after it.
            (At::CommandEscape | At::IgnoredEscape, byte) => {
                self.at = At::Escape;
                return self.read(byte);
            }
        };
    }

    fn shows(&mut self, byte: u8) {
        let is_of_one = byte.is_ascii_graphic() && !b"\"'!*(){}|\\^<>`".contains(&byte);
        if !is_of_one {
            self.word_ends();
        } else if self.word.len() <= MAX_ADDRESS_BYTES {
            self.word.push(byte);
        }
    }

    fn word_ends(&mut self) {
        let word = std::mem::take(&mut self.word);
        if self.in_link || word.len() > MAX_ADDRESS_BYTES {
            return;
        }
        // An address may stand right after another word, and what ends a
        // sentence is none of it.
        let word = String::from_utf8_lossy(&word);
        let Some(from) = word.find("https://") else {
            return;
        };
        self.found(word[from..].trim_end_matches([':', ',', '.', '?', '~', '[', ']']));
    }

    /// Carries out the command that is given, if it begins or ends a link.
    fn commands(&mut self) {
        let command = std::mem::take(&mut self.command);
        let Some(link) = command.strip_prefix(b"8;") else {
            return;
        };
        self.word_ends();
        let link = String::from_utf8_lossy(link);
        let address = link.split_once(';').map_or("", |(_, address)| address);
        self.in_link = !address.is_empty();
        self.found(address);
    }

    fn found(&mut self, address: &str) {
        let is_shown = address.bytes().all(|b| b.is_ascii_graphic());
        let is_one = address.len() <= MAX_ADDRESS_BYTES
            && is_shown
            && address.starts_with("https://")
            && Url::parse(address).is_some();
        let is_known = self.seen.iter().any(|seen| seen == address);
        if is_one && !is_known && self.seen.len() < MAX_ADDRESSES {
            self.seen.push(address.to_owned());
        }
    }
}

#[cfg(test)]
mod tests {
    use prima::testkit::{text, vectors};

    use super::*;

    fn read(written: &str) -> Vec<String> {
        Logins::new().reads(written.as_bytes())
    }

    /// The one address each program's own login asks for, found however its
    /// bytes are cut. OpenCode asks for a choice first.
    #[test]
    fn each_program_s_own_login_is_found_by_its_address() {
        let vectors = vectors("program_logins");
        vectors.assert_sections(&["logins"], &[]);
        let logins = vectors.cases("logins");
        let begins = [
            (
                "claude-code",
                Some("https://claude.ai/oauth/authorize?z-SCRUBBED"),
            ),
            ("openai-codex", Some("https://auth.openai.com/codex/device")),
            (
                "antigravity",
                Some("https://accounts.google.com/o/oauth2/auth?access_type=offline&"),
            ),
            ("opencode", None),
            (
                "grok",
                Some("https://cursor.com/api/auth/login?redirect_uri="),
            ),
        ];
        assert_eq!(logins.len(), begins.len());
        for (login, (program, begins)) in logins.iter().zip(begins) {
            assert_eq!(text(&login["program"]), program);
            let written = text(&login["writes"]);
            let found = read(written);
            assert_eq!(found.len(), usize::from(begins.is_some()), "{program}");
            for address in &found {
                assert!(address.starts_with(begins.unwrap()), "{program}: {address}");
                // It is what the program wrote, whole.
                let after = written.split(address.as_str()).nth(1).unwrap();
                assert!(after.starts_with(['\n', '\u{1b}', '\u{7}']), "{program}");
            }
            for size in [1, 2, 3, 7, 64] {
                let mut logins = Logins::new();
                let pieces = written.as_bytes().chunks(size);
                let pieced: Vec<_> = pieces.flat_map(|it| logins.reads(it)).collect();
                assert_eq!(pieced, found, "{program} in pieces of {size}");
            }
        }
    }

    #[test]
    fn an_address_is_whole_once_something_follows_it() {
        let mut logins = Logins::new();
        assert!(logins.reads(b"go to https://a.example/si").is_empty());
        assert!(logins.reads(b"gn?x=1").is_empty());
        assert_eq!(logins.reads(b"\r\n"), ["https://a.example/sign?x=1"]);
        // DrawnId again it is the same, and another one is another.
        let again = b"https://a.example/sign?x=1 https://a.example/sign?x=2 ";
        assert_eq!(logins.reads(again), ["https://a.example/sign?x=2"]);
    }

    #[test]
    fn an_address_is_read_as_a_terminal_shows_it() {
        for (written, found) in [
            // Colours are within a word, and a move of the cursor is not.
            ("https://a.ex\x1b[1mample/x\x1b[0m\n", "https://a.example/x"),
            ("https://a.example/x\x1b[2Ky\n", "https://a.example/x"),
            // The words of a link say nothing of where it goes.
            (
                "\x1b]8;id=1;https://a.example/x\x1b\\https://b.example/\x1b]8;;\x1b\\ \n",
                "https://a.example/x",
            ),
            ("See (https://a.example/x).\n", "https://a.example/x"),
            ("at:https://a.example/x, or\n", "https://a.example/x"),
            // What a terminal is told of its title is not shown.
            (
                "\x1b]0;https://t.example/ \x07https://a.example/x\n",
                "https://a.example/x",
            ),
            (
                "\x1bPq https://t.example/ \x1b\\https://a.example/x\n",
                "https://a.example/x",
            ),
            ("\x1b(Bhttps://a.example/x \n", "https://a.example/x"),
        ] {
            assert_eq!(read(written), [found], "{written:?}");
        }
    }

    /// Nothing a person would take for another's address, or that says
    /// something else than it shows, is one.
    #[test]
    fn what_is_no_address_a_person_may_open_is_not_found() {
        let long = format!("https://a.example/{} ", "x".repeat(MAX_ADDRESS_BYTES));
        for written in [
            "http://a.example/ ",
            "https:// ",
            "https://claude.ai@b.example/ ",
            "https://\u{430}.example/ ",
            "HTTPS://A.EXAMPLE/ ",
            "\x1b]8;;http://a.example/\x07sign in\x1b]8;;\x07 ",
            "\x1b]8;;https://a.example/\u{202e}x\x07sign in\x1b]8;;\x07 ",
            "\x1b]8;;javascript:alert(1)\x07https://a.example/\x1b]8;;\x07 ",
            &long,
        ] {
            assert_eq!(read(written), [] as [&str; 0], "{written:?}");
        }
        let many: String = (0..100)
            .map(|at| format!("https://a.example/{at} "))
            .collect();
        assert_eq!(read(&many).len(), MAX_ADDRESSES);
    }
}
