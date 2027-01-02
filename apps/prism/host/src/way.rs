// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person pastes to add a home: its address, its private link, an
//! invitation by either, or the setup link that `cyfr up` prints.
//!
//! An address is read as people write them: without its scheme, in capitals, or
//! with the path of some page there. What it leads to is one home in its one
//! spelling. A private link names its home by that one's key, and is read as the
//! page of a directory has it too, where a home hands it out. Beside either is
//! the word that lets its person in, where it brings one.

use prima::device::wire::Admission;
use prima::identity::grammar::Home;
use prima::link::{Given, NoLink, PAGE, PlainLink, is_private_host};
use prima::net::is_this_computer;

use crate::links::HOME_SCHEME;
use crate::system::page::MAX_ADDRESS_CHARS;
use crate::wire::Text;

/// The page a setup link opens, and the page an invitation does.
const SETUP: &str = "/setup";
const INVITE: &str = "/invite";

/// The way to a home.
#[derive(Debug)]
pub struct Way {
    pub to: To,
    pub admission: Option<Admission>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum To {
    Address(Home),
    Link(PlainLink),
}

/// Why nobody can be led anywhere by what was pasted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Astray {
    /// It is no address of a home, or the name one has by its link, to which
    /// no address leads.
    NoAddress,
    /// It is a link of some kind, and a part of it is missing.
    Broken,
    /// It is a private link for an app that is newer than this one.
    Newer,
}

impl From<NoLink> for Astray {
    fn from(why: NoLink) -> Self {
        match why {
            NoLink::Newer => Self::Newer,
            NoLink::NotOne => Self::Broken,
        }
    }
}

/// Whether `text` is meant to be a private link, whole or not.
fn is_link(text: &str) -> bool {
    let scheme = text.split(':').next().unwrap_or_default();
    scheme.len() < text.len() && scheme.eq_ignore_ascii_case(HOME_SCHEME)
}

/// Whether `link`, which was pressed somewhere, is one to show in the field for
/// one, whether it is whole or not.
pub(crate) fn leads_to_a_home(link: &str) -> bool {
    let is_shown = link.bytes().all(|byte| byte.is_ascii_graphic());
    is_shown && link.len() <= MAX_ADDRESS_CHARS && is_link(link)
}

impl Way {
    /// The way by a private link, in either of its forms.
    fn given(text: &str) -> Result<Self, Astray> {
        let Given { link, admission } = Given::parse(text)?;
        let to = To::Link(link);
        Ok(Self { to, admission })
    }

    pub fn parse(pasted: &str) -> Result<Self, Astray> {
        let pasted = pasted.trim();
        if is_link(pasted) {
            return Self::given(pasted);
        }
        let (scheme, rest) = match pasted.split_once("://") {
            Some((scheme, rest)) => (Some(scheme.to_ascii_lowercase()), rest),
            None => (None, pasted),
        };
        let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
        let (authority, page) = rest.split_at(end);
        let authority = authority.to_ascii_lowercase();
        let host = authority.split(':').next().unwrap_or_default();
        if is_private_host(host) {
            return Err(Astray::NoAddress);
        }
        let usual = if is_this_computer(host) {
            "http"
        } else {
            "https"
        };
        let scheme = scheme.unwrap_or_else(|| usual.to_owned());
        let port = if scheme == "http" { ":80" } else { ":443" };
        let authority = authority.strip_suffix(port).unwrap_or(&authority);
        let home = Home::parse(&format!("{scheme}://{authority}")).ok_or(Astray::NoAddress)?;
        let (path, word) = page.split_once('#').unwrap_or((page, ""));
        // Whose page it is says nothing of the link that it has.
        if path == PAGE {
            return Self::given(&Text(format!("{}{PAGE}#{word}", home.as_str())));
        }
        let admission = match path.trim_end_matches('/') {
            SETUP => Some(Admission::setup(word).ok_or(Astray::Broken)?),
            INVITE => Some(Admission::invitation(word).ok_or(Astray::Broken)?),
            _ => None,
        };
        let to = To::Address(home);
        Ok(Self { to, admission })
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
            let To::Address(home) = way.to else {
                panic!("{pasted} is no address");
            };
            (home.as_str().to_owned(), word)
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
            ("alice.localhost:4000", "http://alice.localhost:4000"),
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
            "h-abcdefghijklmnopqrst234567.localhost:4000",
            "http://H-abcdefghijklmnopqrst234567.localhost:4000/",
            "https://h-abcdefghijklmnopqrst234567.localhost",
        ] {
            assert_eq!(led(pasted), Err(Astray::NoAddress), "{pasted}");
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

    #[test]
    fn a_private_link_leads_by_itself_and_brings_its_word_beside() {
        let code = "A".repeat(43);
        let link = format!("cyfr://link/1/4000/tcAbc-_9/{code}");
        for (pasted, is_let_in) in [
            (format!(" {link}\n"), false),
            (format!("{link}/invite#{code}"), true),
        ] {
            let way = Way::parse(&pasted).unwrap();
            assert!(matches!(way.to, To::Link(to) if to.as_str() == link));
            assert_eq!(way.admission.is_some(), is_let_in);
        }
        for (pasted, why) in [
            (link.replace("/1/", "/2/"), Astray::Newer),
            (format!("{link}/invite"), Astray::Broken),
            (link.replace(&format!("/{code}"), ""), Astray::Broken),
            (link.to_uppercase(), Astray::Broken),
            ("cyfr://".to_owned(), Astray::Broken),
        ] {
            assert_eq!(led(&pasted), Err(why), "{pasted}");
        }
    }

    /// A home hands its link out by a page, whose own address leads to no home.
    #[test]
    fn a_link_is_read_as_a_page_has_it() {
        let vectors = prima::testkit::vectors("link");
        let text = |it: &serde_json::Value| it.as_str().unwrap().to_owned();
        for case in vectors.cases("pages") {
            let page = text(&case["page"]);
            let without_scheme = page.replacen("https://", "", 1);
            let written = [page.clone(), format!(" {page}\n"), without_scheme];
            for pasted in written {
                let way = Way::parse(&pasted).unwrap();
                let To::Link(link) = way.to else {
                    panic!("{pasted}");
                };
                assert!(text(&case["text"]).starts_with(link.as_str()), "{pasted}");
                let brings = text(&case["text"]).contains('#');
                assert_eq!(way.admission.is_some(), brings, "{pasted}");
            }
        }
        let rest = format!("4000/tcAbc/{}", "A".repeat(43));
        let token = "0f".repeat(32);
        for (after, why) in [
            (format!("#2/{rest}"), Astray::Newer),
            (format!("#1/{rest}/setup/{token}"), Astray::Broken),
            (format!("#1/{rest}/invite"), Astray::Broken),
            (String::new(), Astray::Broken),
        ] {
            let pasted = format!("https://cyfr.run/open{after}");
            assert_eq!(Way::parse(&pasted).err(), Some(why), "{pasted}");
        }
    }
}
