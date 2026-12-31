// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person pastes to add a home: its address, an invitation to it, or
//! the setup link that `cyfr up` prints.
//!
//! It is read as people write addresses: without its scheme, in capitals, or
//! with the path of some page there. What it leads to is one home in its one
//! spelling, and the word that lets its person in, where it brings one.

use prima::device::wire::Admission;
use prima::identity::grammar::Home;

use crate::links::is_this_computer;

/// The page a setup link opens, and the page an invitation does.
const SETUP: &str = "/setup";
const INVITE: &str = "/invite";

/// The way to a home.
#[derive(Debug)]
pub struct Way {
    pub home: Home,
    pub admission: Option<Admission>,
}

/// Why nobody can be led anywhere by what was pasted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Astray {
    /// It is no address of a home.
    NoAddress,
    /// Nothing is sent to another computer without TLS.
    Unprotected,
    /// It is a setup link or an invitation, and a part of it is missing.
    Broken,
}

impl Way {
    pub fn parse(pasted: &str) -> Result<Self, Astray> {
        let pasted = pasted.trim();
        let (scheme, rest) = match pasted.split_once("://") {
            Some((scheme, rest)) => (Some(scheme.to_ascii_lowercase()), rest),
            None => (None, pasted),
        };
        let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
        let (authority, page) = rest.split_at(end);
        let authority = authority.to_ascii_lowercase();
        let host = authority.split(':').next().unwrap_or_default();
        let is_here = is_this_computer(host);
        let scheme = scheme.unwrap_or_else(|| if is_here { "http" } else { "https" }.to_owned());
        let port = if scheme == "http" { ":80" } else { ":443" };
        let authority = authority.strip_suffix(port).unwrap_or(&authority);
        let home = Home::parse(&format!("{scheme}://{authority}")).ok_or(Astray::NoAddress)?;
        if scheme == "http" && !is_here {
            return Err(Astray::Unprotected);
        }
        let (path, word) = page.split_once('#').unwrap_or((page, ""));
        let admission = match path.trim_end_matches('/') {
            SETUP => Some(Admission::setup(word).ok_or(Astray::Broken)?),
            INVITE => Some(Admission::invitation(word).ok_or(Astray::Broken)?),
            _ => None,
        };
        Ok(Self { home, admission })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn led(pasted: &str) -> Result<(String, &'static str), Astray> {
        Way::parse(pasted).map(|way| {
            let word = match way.admission {
                Some(Admission::Setup(_)) => "setup",
                Some(Admission::Invitation(_)) => "invitation",
                None => "",
            };
            (way.home.as_str().to_owned(), word)
        })
    }

    #[test]
    fn an_address_is_read_as_people_write_one() {
        for (pasted, home) in [
            ("https://alice.example", "https://alice.example"),
            (" alice.example\n", "https://alice.example"),
            ("HTTPS://Alice.Example:443/", "https://alice.example"),
            (
                "alice.example:8443/threads?x=1#y",
                "https://alice.example:8443",
            ),
            ("localhost:4000", "http://localhost:4000"),
            ("http://127.0.0.1:4000/login", "http://127.0.0.1:4000"),
            ("http://localhost:80", "http://localhost"),
            (
                "h-abcdefghijkl2345.localhost:4000",
                "http://h-abcdefghijkl2345.localhost:4000",
            ),
            // A page there that brings no word is the home's address.
            ("alice.example/setups#x", "https://alice.example"),
        ] {
            assert_eq!(led(pasted), Ok((home.to_owned(), "")), "{pasted}");
        }
        for pasted in [
            "",
            "   ",
            "https://",
            "alice example",
            "me@alice.example",
            "ftp://alice.example",
            "https://alice.example:0443x",
            "http://[::1]:4000",
        ] {
            assert_eq!(led(pasted), Err(Astray::NoAddress), "{pasted}");
        }
    }

    #[test]
    fn nothing_goes_to_another_computer_without_tls() {
        for pasted in [
            "http://alice.example",
            "http://192.168.1.5:4000",
            "http://localhost.example",
        ] {
            assert_eq!(led(pasted), Err(Astray::Unprotected), "{pasted}");
        }
    }

    #[test]
    fn a_link_brings_the_word_that_lets_its_person_in() {
        let (token, code) = ("0f".repeat(32), "A".repeat(43));
        let here = "http://localhost:4000";
        for (pasted, came) in [
            (format!("{here}/setup#{token}"), (here, "setup")),
            (
                format!("https://alice.example/invite#{code}\n"),
                ("https://alice.example", "invitation"),
            ),
            (
                format!("alice.example/invite/#{code}"),
                ("https://alice.example", "invitation"),
            ),
        ] {
            assert_eq!(led(&pasted), Ok((came.0.to_owned(), came.1)), "{pasted}");
        }
        for broken in [
            format!("{here}/setup#{}", &token[1..]),
            format!("{here}/setup#{}", token.to_uppercase()),
            format!("{here}/setup"),
            format!("https://alice.example/invite#{}", &code[1..]),
            format!("https://alice.example/invite#{token}"),
        ] {
            assert_eq!(led(&broken), Err(Astray::Broken), "{broken}");
        }
        // What was pasted is in no word that is printed of it.
        let way = Way::parse(&format!("{here}/setup#{token}")).unwrap();
        assert!(!format!("{way:?}").contains(&token));
    }
}
