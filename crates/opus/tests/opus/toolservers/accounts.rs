// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A server whose credential is an account its person signed in to at a
//! provider: its token ends, and is renewed before a request goes with it.

use prima::teller::{Envelope, Grant, GrantCode, TellerRefusal};
use sanctum::ops::{VaultAuthorize, VaultHandlers, VaultPut};
use sanctum::{Addresses, CameBack};

use super::*;

const CLIENT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8701";
const ACCOUNT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8702";
pub(super) const PROVIDER: &str = "id.example";
const MINUTE_MS: u64 = 60_000;

/// The provider, wherever it is asked for by whoever connects an account.
struct There;

impl Addresses for There {
    fn pin<'a>(
        &'a self,
        _host: &'a str,
        port: u16,
    ) -> prima::task::BoxFuture<'a, Result<std::net::SocketAddr, Refusal>> {
        Box::pin(async move { Ok((public(), port).into()) })
    }
}

/// What the teller did, in order: a token renewed, or a request sent with
/// the credential at this revision.
#[derive(Debug, PartialEq, Eq)]
enum Did {
    Renews,
    Sends(u64),
}

use Did::{Renews, Sends};

fn granted(envelope: &str, expires_at: u64) -> Result<Answer, Refusal> {
    Ok(Answer::Granted {
        envelope: Envelope(envelope.to_owned()),
        expires_at: Some(expires_at),
        scopes: None,
    })
}

/// How a server is said to be reached with the account.
fn with_account() -> Value {
    let attached = json!({
        "entry": ACCOUNT, "header": "authorization", "template": "Bearer {}"
    });
    json!({ "url": { "url": URL, "attached": attached } })
}

fn only_there(hosts: &[&str]) -> Value {
    json!({ "hosts": hosts, "scheme": "https", "port": 443, "methods": ["POST"], "paths": [] })
}

impl Home {
    fn tells(&self, answer: Result<Answer, Refusal>) {
        drop(self.custody.clone().answers(answer));
    }

    fn now(&self) -> u64 {
        self.sanctum.store().now().0
    }

    async fn puts(&self, who: &Caller, raw: RawCall) -> Result<Value, GateRejection> {
        let first = self.sanctum.clone();
        let answered = self.sanctum.gate().answer::<VaultPut>(
            who,
            raw,
            move |call| Box::pin(async move { VaultHandlers::put(&*first, call).await }),
            unrepeatable,
        );
        Ok(serde_json::from_str(answered.await?.get()).unwrap())
    }

    async fn authorizes(&self, who: &Caller, raw: RawCall) -> Result<Value, GateRejection> {
        let first = self.sanctum.clone();
        let answered = self.sanctum.gate().answer::<VaultAuthorize>(
            who,
            raw,
            move |call| Box::pin(async move { VaultHandlers::authorize(&*first, call).await }),
            unrepeatable,
        );
        Ok(serde_json::from_str(answered.await?.get()).unwrap())
    }

    /// `args` as the call that is answered so waits for, signed for.
    async fn signs_for(
        &self,
        who: &Caller,
        waits: Result<Value, GateRejection>,
        args: &Value,
    ) -> RawCall {
        let card = waits.unwrap_err().card().expect("it is signed for");
        signs(&self.sanctum, who, card).await;
        RawCall {
            confirmation: Some(card),
            ..raw(None, args)
        }
    }

    /// The person of `who` signs in at the provider again, for an account
    /// whose token ends at `expires_at` and that may be sent to `hosts`.
    async fn signs_in(&self, who: &Caller, revision: u64, hosts: &[&str], expires_at: u64) {
        let came = self.goes_to_sign_in(who, revision, hosts).await;
        self.tells(granted("tokens", expires_at));
        let vault = self.sanctum.vault();
        vault.connect(who, came, &There).await.unwrap();
    }

    /// The same up to where they come back from the provider.
    async fn goes_to_sign_in(&self, who: &Caller, revision: u64, hosts: &[&str]) -> CameBack {
        let args = json!({
            "entry": ACCOUNT, "revision": revision, "name": "Tools", "provider": "example",
            "destination": only_there(hosts), "placement": "authorization: Bearer {}",
            "returns": "browser",
        });
        let waits = self.authorizes(who, raw(None, &args)).await;
        let signed = self.signs_for(who, waits, &args).await;
        self.tells(Ok(Answer::Begun {
            attempt: Envelope("an attempt".to_owned()),
            challenge: "a challenge".to_owned(),
        }));
        let begun = self.authorizes(who, signed).await.unwrap();
        let url = begun["authorizing"]["url"].as_str().unwrap().to_owned();
        let state = url.split("&state=").nth(1).unwrap();
        CameBack {
            state: state.split('&').next().unwrap().to_owned(),
            code: GrantCode("a code".to_owned()),
        }
    }

    /// A home whose `github` is reached with an account whose token ends in
    /// an hour, and offers `get`.
    pub(super) async fn with_an_account() -> (Self, Caller) {
        let (home, who) = Self::live().await;
        let client = json!({
            "entry": CLIENT, "revision": 1, "name": "Example app", "kind": "oauth_client",
            "provider": "Example", "disclosable": false, "destination": only_there(&[PROVIDER]),
            "client": {
                "id": "client-1", "sign_in_url": "https://id.example/authorize",
                "exchange_url": "https://id.example/token",
            },
            "sealed": {
                "kid": "intake-1", "enc": "e".repeat(87), "ciphertext": "c".repeat(40)
            },
        });
        let waits = home.puts(&who, raw(None, &client)).await;
        let signed = home.signs_for(&who, waits, &client).await;
        home.tells(Ok(Answer::Sealed {
            envelope: Envelope("a client".to_owned()),
        }));
        home.puts(&who, signed).await.unwrap();
        let hour = home.now() + 60 * MINUTE_MS;
        home.signs_in(&who, 1, &[HOST], hour).await;
        let args = json!({ "server": "github", "at": with_account() });
        let waits = home.create(&who, raw(None, &args)).await;
        let signed = home.signs_for(&who, waits, &args).await;
        home.create(&who, signed).await.unwrap();
        home.offers(json!([tool("get")]));
        home.round().await;
        let listed = home.list_by(&who, json!({})).await.unwrap();
        assert_eq!(listed["servers"]["servers"][0]["state"], "connected");
        (home, who)
    }

    /// What the teller did since it was asked `from` jobs.
    fn did(&self, from: usize) -> Vec<Did> {
        let asked = self.custody.asked().split_off(from).into_iter();
        let did = asked.map(|(job, _)| match job {
            Job::Exchange {
                grant: Grant::Refresh { .. },
                ..
            } => Renews,
            Job::Send { binding, .. } => Sends(binding.revision),
            _ => panic!("nothing else is asked of it"),
        });
        did.collect()
    }

    /// The account's token is renewed, for an hour from now.
    pub(super) fn renewed_for_an_hour(&self) {
        self.renews(granted("tokens 2", self.now() + 60 * MINUTE_MS));
    }

    /// The provider is found for one renewal, which comes to `answer`.
    fn renews(&self, answer: Result<Answer, Refusal>) {
        self.hosts.release(PROVIDER);
        self.tells(answer);
    }

    /// A use of `get`, and what the teller did for it.
    async fn uses_get(&self, who: &Caller) -> (Result<Value, GateRejection>, Vec<Did>) {
        let from = self.custody.asked().len();
        let came = self.call(who, uses(None, "get", json!({}))).await;
        (came, self.did(from))
    }
}

/// Whoever connects an account again is told that a server goes on with it, and that it
/// stops where the account may not be sent to it any more.
#[tokio::test]
async fn the_card_of_an_account_says_whether_a_server_goes_on_with_it() {
    let (home, who) = Home::with_an_account().await;
    for (host, label) in [
        (HOST, "Keeps working with the new one"),
        ("elsewhere.example", "Stops until you set it up again"),
    ] {
        let args = json!({
            "entry": ACCOUNT, "revision": 2, "name": "Tools", "provider": "example",
            "destination": only_there(&[host]), "placement": "authorization: Bearer {}",
            "returns": "browser",
        });
        let waits = home.authorizes(&who, raw(None, &args)).await;
        let card = waits.unwrap_err().card().expect("it is signed for");
        let facts = raised(&home.sanctum, &who, card).await.facts;
        let its = facts
            .iter()
            .find(|it| it.value.contains("Tool server github: "));
        assert_eq!(its.map(|it| &*it.label), Some(label), "{facts:?}");
    }
}

/// Whoever signed for an account to go on with a server signed for that server as it was:
/// one that offers other tools by the time they are back is not given it by that.
#[tokio::test]
async fn an_account_is_given_to_no_server_that_was_changed_while_its_person_signed_in() {
    let hour = 60 * MINUTE_MS;
    for is_changed in [false, true] {
        let (home, who) = Home::with_an_account().await;
        let came = home.goes_to_sign_in(&who, 2, &[HOST]).await;
        if is_changed {
            let args = json!({
                "server": "github", "seen": 1, "at": with_account(), "tools": ["get"],
            });
            let waits = home.update(&who, raw(None, &args)).await;
            let signed = home.signs_for(&who, waits, &args).await;
            home.update(&who, signed).await.unwrap();
        }
        home.tells(granted("tokens", home.now() + hour));
        let vault = home.sanctum.vault();
        let connected = vault.connect(&who, came, &There).await;
        assert_eq!(connected.is_err(), is_changed);
        // The server has the account that it had, or the new one. What the provider would
        // have said was not asked for where it is the one before, and so is the answer.
        home.answers(json!({ "content": [] }));
        let (came, did) = home.uses_get(&who).await;
        let sent = if is_changed { 1 } else { 2 };
        assert_eq!((came.is_ok(), did), (!is_changed, vec![Sends(sent)]));
    }
}

/// An account's token that is about to run out is renewed before the request
/// it would go with: a use of a tool, and an asking with nobody there. The
/// request goes with what it was renewed to.
#[tokio::test]
async fn a_token_that_ends_is_renewed_before_a_request_goes_with_it() {
    let (home, who) = Home::with_an_account().await;
    home.answers(json!({ "content": [] }));
    let (came, did) = home.uses_get(&who).await;
    assert_eq!((came.is_ok(), did), (true, vec![Sends(1)]));
    home.clock.advance_ms(59 * MINUTE_MS);
    home.renews(granted("tokens 2", home.now() + 60 * MINUTE_MS));
    home.answers(json!({ "content": [] }));
    let (came, did) = home.uses_get(&who).await;
    assert_eq!((came.is_ok(), did), (true, vec![Renews, Sends(2)]));
    home.clock.advance_ms(60 * MINUTE_MS);
    let from = home.custody.asked().len();
    home.renews(granted("tokens 3", home.now() + 60 * MINUTE_MS));
    home.offers(json!([tool("get")]));
    home.round().await;
    assert_eq!(home.did(from), [Renews, Sends(3), Sends(3)]);
}

/// Where the provider cannot be asked for the next token, what is over before this one
/// ends goes with it: an asking is, and has no longer than that. A use may take longer.
#[tokio::test]
async fn what_ends_before_its_token_goes_with_it_though_that_is_not_renewed() {
    let (home, who) = Home::with_an_account().await;
    home.clock.advance_ms(59 * MINUTE_MS + 40_000);
    let unmet = || {
        home.renews(Ok(Answer::Refused {
            why: TellerRefusal::ConnectFailed,
            sent: false,
        }));
    };
    let from = home.custody.asked().len();
    unmet();
    home.answers(json!({ "capabilities": { "tools": {} } }));
    unmet();
    home.answers(json!({ "tools": [tool("get")] }));
    home.round().await;
    assert_eq!(home.did(from), [Renews, Sends(1), Renews, Sends(1)]);

    unmet();
    let (came, did) = home.uses_get(&who).await;
    let unmet = (Class::Unavailable, "connect_failed".to_owned());
    assert_eq!((why(came), did), (unmet, vec![Renews]));
}

/// While the server's own address is looked up another call may renew the account. The
/// request goes with what it was renewed to, and has all of its own time.
#[tokio::test]
async fn a_request_has_the_time_of_the_token_that_it_leaves_with() {
    let (home, _) = Home::with_an_account().await;
    home.clock.advance_ms(59 * MINUTE_MS + 40_000);
    home.renews(Ok(Answer::Refused {
        why: TellerRefusal::ConnectFailed,
        sent: false,
    }));
    home.hosts.holds(HOST);
    let before = home.hosts.looked_up().len();
    let from = home.custody.asked().len();
    let mut round = Box::pin(home.round());
    let looks = async {
        while !home.hosts.looked_up()[before..].iter().any(|it| it == HOST) {
            tokio::task::yield_now().await;
        }
    };
    tokio::select! {
        biased;
        () = &mut round => panic!("nothing waits"),
        () = looks => {}
    }
    // The one that could not be renewed is over by the time that the address is there.
    let account = EntryId::parse(ACCOUNT).unwrap();
    sanctum::testing::lasts_until(&home.sanctum, account, home.now() + 60 * MINUTE_MS).await;
    home.clock.advance_ms(MINUTE_MS);
    home.offers(json!([tool("get")]));
    (0..2).for_each(|_| home.hosts.release(HOST));
    round.await;
    assert_eq!(home.did(from), [Renews, Sends(2), Sends(2)]);
    let asked = home.custody.asked().split_off(from).into_iter();
    let most = asked.filter_map(|(job, _)| match job {
        Job::Send { limits, .. } => Some(limits.timeout_ms),
        _ => None,
    });
    assert!(most.min() > Some(5_000), "it has its own time");
}

/// Nothing goes where the token could not be renewed, and whoever looks, or
/// uses a tool, is told why. That nobody knows what
/// became of a renewal is not that nobody knows what the server did.
#[tokio::test]
async fn whoever_has_an_account_that_is_not_renewed_is_told_why() {
    let refused = |why| Ok(Answer::Refused { why, sent: true });
    for (answers, reason) in [
        (vec![refused(TellerRefusal::GrantRefused)], "grant_refused"),
        // It is asked once more what it came to.
        (vec![refused(TellerRefusal::Timeout); 2], "grant_unfinished"),
    ] {
        let (home, who) = Home::with_an_account().await;
        home.clock.advance_ms(60 * MINUTE_MS);
        let renews: Vec<_> = answers.iter().map(|_| Renews).collect();
        // Once for the use, and once for the asking after it.
        (0..2).for_each(|_| home.hosts.release(PROVIDER));
        answers.iter().for_each(|it| home.tells(it.clone()));
        let (came, did) = home.uses_get(&who).await;
        assert_eq!(why(came), (Class::SetupRequired, reason.to_owned()));
        assert_eq!(did, renews);
        answers.into_iter().for_each(|it| home.tells(it));
        home.round().await;
        let listed = home.list_by(&who, json!({})).await.unwrap();
        let stands = &listed["servers"]["servers"][0];
        assert_eq!(
            (&stands["state"], &stands["reason"]),
            (&json!("failing"), &json!("credential"))
        );
    }
}

/// The provider takes its time, and in it its person may take back what they
/// signed for: what the request stands on is found again once the token is
/// renewed, and the token goes nowhere it was not allowed by then.
#[tokio::test]
async fn a_renewed_token_goes_only_where_it_is_allowed_by_then() {
    let (home, who) = Home::with_an_account().await;
    home.clock.advance_ms(60 * MINUTE_MS);
    let mut uses = Box::pin(home.uses_get(&who));
    let looks = async {
        while !home.hosts.looked_up().iter().any(|it| it == PROVIDER) {
            tokio::task::yield_now().await;
        }
    };
    tokio::select! {
        biased;
        (came, did) = &mut uses => panic!("nothing was renewed: {came:?}, {did:?}"),
        () = looks => {}
    }
    home.delete_by(&who, "github").await.unwrap();
    home.renews(granted("tokens 2", home.now() + 60 * MINUTE_MS));
    let (came, did) = uses.await;
    assert_eq!(why(came), (Class::Stale, "tool_changed".to_owned()));
    assert_eq!(did, [Renews]);
}
