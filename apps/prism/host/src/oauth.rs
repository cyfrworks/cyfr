// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The return of a provider's grant to the native host.
//!
//! A grant is bound to the session that asked for it. The host takes the
//! grant's `state` from the provider's own address, keeps it in memory
//! alone, and posts a code only to the home that asked, once, in its time
//! and in its session. A link that starts the app therefore finds nothing
//! here, and the connection is begun again.

use prima::identity::grammar::Home;
use prima::json::Value;
use prima::{EntryId, Secret};

use crate::links::{GrantState, Page, Return};
use crate::outside::Wall;
use crate::wire::{Fields, Unfit};

/// Where a home takes the code.
pub const CALLBACK_PATH: &str = "/auth/oauth/callback";

/// The most characters a provider's page has, which a home writes with every
/// scope it asks for (`contracts/catalog/vault.yaml`).
pub const MAX_URL_CHARS: usize = 4_096;

/// The answer of `vault.authorize`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Authorizing {
    pub entry: EntryId,
    pub url: String,
    pub expires_at: Wall,
}

impl Authorizing {
    /// The answer `value` is.
    pub(crate) fn read(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "answer")?.only("answer", &["authorizing"], &[])?;
        let of = Fields::of(fields.need("authorizing", Some)?, "authorizing")?;
        let of = of.only("authorizing", &["entry", "url", "expires_at"], &[])?;
        Ok(Self {
            entry: of.need("entry", |it| EntryId::parse(it.as_text()?).ok())?,
            url: of.need("url", Value::as_text)?.to_owned(),
            expires_at: of.need("expires_at", Value::as_integer)?,
        })
    }
}

/// Why no browser is opened for a grant.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unopenable {
    /// The provider's address is none a person is sent to.
    Address,
    /// It names no state, more than one, or one that is not a native
    /// grant's.
    State,
    Expired,
}

struct Pending {
    home: Home,
    epoch: u64,
    entry: EntryId,
    state: GrantState,
    expires_at: Wall,
}

/// What the host posts to `CALLBACK_PATH` of `home`, under that home's
/// session and its exact origin.
pub struct Redeem {
    pub home: Home,
    pub epoch: u64,
    pub entry: EntryId,
    pub state: GrantState,
    pub code: Secret<String>,
}

impl std::fmt::Debug for Redeem {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a code for {} at {}", self.entry, self.home.as_str())
    }
}

/// What became of a code that was handed to its home.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Handed {
    /// The home took it, and the account is connected.
    Taken,
    /// It did not.
    Refused,
    /// The home's answer was lost, or says that it does not know.
    Unknown,
}

/// What a link that names a grant comes to.
#[derive(Debug)]
pub enum Returned {
    Redeem(Redeem),
    /// It brought its code before. Its page's button may be pressed twice.
    Again,
    /// No grant waits for it: it was not finished here, was cancelled or has
    /// lapsed. The person is offered to begin again.
    NotFinished,
}

/// The grant that a provider's page is for.
pub(crate) fn state_of(page: &Page) -> Option<GrantState> {
    GrantState::parse(&page.parameter("state")?)
}

/// The grants this process has open.
#[derive(Default)]
pub struct Grants {
    pending: Vec<Pending>,
    /// Those whose codes were handed on, until each would have lapsed.
    used: Vec<Pending>,
}

impl Grants {
    /// Begins the grant `home` answered in its session `epoch`, and answers
    /// the provider's page to open.
    pub fn begin(
        &mut self,
        home: &Home,
        epoch: u64,
        answer: &Authorizing,
        now: Wall,
    ) -> Result<Page, Unopenable> {
        let page = Page::within(&answer.url, MAX_URL_CHARS)
            .filter(|page| page.as_str().starts_with("https://"))
            .ok_or(Unopenable::Address)?;
        let state = state_of(&page).ok_or(Unopenable::State)?;
        if now >= answer.expires_at {
            return Err(Unopenable::Expired);
        }
        // One entry is connected once at a time.
        self.cancel(home, answer.entry);
        self.pending.push(Pending {
            home: home.clone(),
            epoch,
            entry: answer.entry,
            state,
            expires_at: answer.expires_at,
        });
        Ok(page)
    }

    /// Whether `back` is the return of a grant that is open.
    pub fn awaits(&self, back: &Return, now: Wall) -> bool {
        let Return::Grant { state, .. } = back else {
            return false;
        };
        let open = self.pending.iter().filter(|it| now < it.expires_at);
        // Each is compared, so that how long it takes says nothing of which.
        open.fold(false, |found, it| (it.state == *state) | found)
    }

    /// The grant `back` returns, or that none waits for it. A sign-in's
    /// return is none of this.
    pub fn returned(&mut self, back: Return, now: Wall) -> Option<Returned> {
        let Return::Grant { state, code } = back else {
            return None;
        };
        self.pending.retain(|it| now < it.expires_at);
        self.used.retain(|it| now < it.expires_at);
        // Each is compared, so that how long it takes says nothing of which.
        let found = self
            .pending
            .iter()
            .enumerate()
            .fold(None, |found, (at, it)| {
                (it.state == state).then_some(at).or(found)
            });
        let is_used = self
            .used
            .iter()
            .fold(false, |found, it| (it.state == state) | found);
        let Some(at) = found else {
            return Some(if is_used {
                Returned::Again
            } else {
                Returned::NotFinished
            });
        };
        let held = self.pending.swap_remove(at);
        let redeem = Redeem {
            home: held.home.clone(),
            epoch: held.epoch,
            entry: held.entry,
            state: held.state.clone(),
            code,
        };
        self.used.push(held);
        Some(Returned::Redeem(redeem))
    }

    /// The home did not take the code of the grant with `state`, which waits
    /// there still: its link may bring it again.
    pub fn untaken(&mut self, state: &GrantState) {
        if let Some(at) = self.used.iter().position(|it| it.state == *state) {
            self.pending.push(self.used.swap_remove(at));
        }
    }

    /// The person cancels: a later link for it finds nothing.
    pub fn cancel(&mut self, home: &Home, entry: EntryId) {
        self.pending
            .retain(|it| it.home != *home || it.entry != entry);
    }

    /// The home's session is over, and every grant it asked for with it.
    pub fn over(&mut self, home: &Home) {
        self.pending.retain(|it| it.home != *home);
        self.used.retain(|it| it.home != *home);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::links::SCHEME;

    const DRAWN: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
    const OTHER: &str = "__79_Pv6-fj39vX08_Lx8O_u7ezr6uno5-bl5OPi4eA";

    fn home() -> Home {
        Home::parse("https://alice.example").unwrap()
    }

    fn entry(nth: u8) -> EntryId {
        EntryId::mint(1, [nth; 10])
    }

    fn answer(nth: u8, query: &str) -> Authorizing {
        Authorizing {
            entry: entry(nth),
            url: format!("https://provider.example/authorize?client_id=c{query}"),
            expires_at: 1_000,
        }
    }

    fn back(drawn: &str) -> Return {
        Return::parse(&format!("{SCHEME}:/oauth?state=n.{drawn}&code=c0de")).unwrap()
    }

    fn redeemed(returned: Option<Returned>) -> Option<Redeem> {
        match returned {
            Some(Returned::Redeem(redeem)) => Some(redeem),
            Some(Returned::NotFinished) => None,
            Some(Returned::Again) => panic!("it was used"),
            None => panic!("a grant's return is read as one"),
        }
    }

    #[test]
    fn a_code_goes_once_to_the_home_that_asked() {
        let mut grants = Grants::default();
        let page = grants
            .begin(&home(), 3, &answer(1, &format!("&state=n.{DRAWN}")), 0)
            .unwrap();
        assert_eq!(page.site(), "provider.example");
        grants
            .begin(&home(), 3, &answer(2, &format!("&state=n%2E{OTHER}")), 0)
            .unwrap();
        let redeem = redeemed(grants.returned(back(DRAWN), 999)).unwrap();
        assert_eq!(
            (redeem.home, redeem.epoch, redeem.entry),
            (home(), 3, entry(1))
        );
        assert_eq!(redeem.state.as_str(), format!("n.{DRAWN}"));
        assert_eq!(redeem.code.expose_secret(), "c0de");
        let again = grants.returned(back(DRAWN), 999);
        assert!(matches!(again, Some(Returned::Again)), "{again:?}");
        // The home did not take it, and the button on its page is there still.
        let state = GrantState::parse(&format!("n.{DRAWN}")).unwrap();
        grants.untaken(&state);
        let redeem = redeemed(grants.returned(back(DRAWN), 999)).unwrap();
        assert_eq!((redeem.epoch, redeem.entry), (3, entry(1)));
        assert!(redeemed(grants.returned(back(OTHER), 999)).is_some());
        // Not once its time is over.
        grants.untaken(&state);
        assert!(redeemed(grants.returned(back(DRAWN), 1_000)).is_none());
    }

    #[test]
    fn a_link_nothing_waits_for_is_not_finished() {
        // The app was started by it: what asked is gone with its process.
        assert!(redeemed(Grants::default().returned(back(DRAWN), 0)).is_none());
        let begun = || {
            let mut grants = Grants::default();
            let answer = answer(1, &format!("&state=n.{DRAWN}"));
            grants.begin(&home(), 1, &answer, 0).unwrap();
            grants
        };
        assert!(redeemed(begun().returned(back(OTHER), 0)).is_none());
        assert!(
            redeemed(begun().returned(back(DRAWN), 1_000)).is_none(),
            "it lapsed"
        );
        let mut cancelled = begun();
        cancelled.cancel(&home(), entry(1));
        assert!(redeemed(cancelled.returned(back(DRAWN), 0)).is_none());
        let mut over = begun();
        over.over(&home());
        assert!(redeemed(over.returned(back(DRAWN), 0)).is_none());
        let mut used = begun();
        assert!(redeemed(used.returned(back(DRAWN), 0)).is_some());
        used.over(&home());
        used.untaken(&GrantState::parse(&format!("n.{DRAWN}")).unwrap());
        assert!(redeemed(used.returned(back(DRAWN), 0)).is_none());
        let mut elsewhere = begun();
        elsewhere.over(&Home::parse("https://bob.example").unwrap());
        assert!(redeemed(elsewhere.returned(back(DRAWN), 0)).is_some());
        let none = Return::parse(&format!("{SCHEME}:/account/none?attempt={DRAWN}"));
        assert!(begun().returned(none.unwrap(), 0).is_none());
    }

    #[test]
    fn no_browser_opens_for_a_grant_that_cannot_return() {
        for query in [
            String::new(),
            "&state=".to_owned(),
            format!("&state=b.{DRAWN}"),
            format!("&state={DRAWN}"),
            format!("&state=n.{}", &DRAWN[1..]),
            format!("&state=n.{DRAWN}&state=n.{OTHER}"),
            format!("#state=n.{DRAWN}"),
        ] {
            let refused = Grants::default().begin(&home(), 1, &answer(1, &query), 0);
            assert_eq!(refused, Err(Unopenable::State), "{query}");
        }
        let mut late = answer(1, &format!("&state=n.{DRAWN}"));
        let begin = |answer: &Authorizing, now| Grants::default().begin(&home(), 1, answer, now);
        assert_eq!(begin(&late, 1_000), Err(Unopenable::Expired));
        for url in [
            "http://localhost/a?state=",
            "https://u@provider.example/?state=",
            "",
        ] {
            late.url = format!("{url}n.{DRAWN}");
            assert_eq!(begin(&late, 0), Err(Unopenable::Address), "{url}");
        }
    }
}
