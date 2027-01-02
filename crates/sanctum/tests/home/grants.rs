// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Accounts at a provider in a home: authorized, connected and renewed, each
//! step by the home's own rows and with no secret among them.

use std::net::SocketAddr;
use std::time::Duration;

use arca::testkit::by_hand;
use prima::identity::grammar::Home as Address;
use prima::placement::Placement;
use prima::teller::{Binding, CredentialKind, Grant, GrantCode, Held, OauthBinding};
use prima::testkit::{integer, own_vectors, text};
use sanctum::ops::{VaultAuthorize, VaultProviders};
use sanctum::testing::{answers_kept, enters_anew, holds_back, renames, renews, revokes};
use sanctum::{Addresses, CameBack, Opened};

use super::accounts::goes_and_is_back;
use super::door::comes_at;
use super::*;

/// This CYFR's client at the provider, and an account there.
const CLIENT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8701";
const ACCOUNT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8702";
const SECOND: &str = "ent_01a09fee-045b-770b-b745-a62792bb8703";

const PAGE: &str = "https://id.example/authorize?access_type=offline";
const EXCHANGE: &str = "https://id.example/token";
/// What the provider hands a person to bring back.
const CODE: &str = "4/0A-canary-code";
const CHALLENGE: &str = "a-challenge";
const GRANT_MS: u64 = 10 * MINUTE_MS;

fn address() -> SocketAddr {
    SocketAddr::from(([104, 18, 6, 192], 443))
}

/// The provider's host is at one address, once whoever asks has waited for
/// it. Every asking is written down.
#[derive(Clone, Default)]
struct Pins(Arc<Mutex<Vec<(String, u16)>>>);

impl Pins {
    fn asked(&self) -> Vec<(String, u16)> {
        self.0.lock().unwrap().clone()
    }
}

impl Addresses for Pins {
    fn pin<'a>(&'a self, host: &'a str, port: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>> {
        Box::pin(async move {
            self.0.lock().unwrap().push((host.to_owned(), port));
            tokio::task::yield_now().await;
            Ok(address())
        })
    }
}

/// The provider's host is found only once a grant's whole time is up.
struct Late(Clock);

impl Addresses for Late {
    fn pin<'a>(&'a self, _host: &'a str, _port: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>> {
        self.0.advance_ms(GRANT_MS);
        Box::pin(async { Ok(address()) })
    }
}

/// Alice's account is called otherwise while the provider's host is being
/// found.
struct Renames<'a>(&'a Home, &'a Caller, &'static str);

impl Addresses for Renames<'_> {
    fn pin<'a>(&'a self, _host: &'a str, _port: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>> {
        Box::pin(async {
            let renamed = json!({ "entry": ACCOUNT, "name": self.2 });
            answer(self.0.update(self.1, renamed).await);
            Ok(address())
        })
    }
}

/// Something is written of Alice's account while the provider's host is being
/// found: after the account was looked at, and before it is asked to be
/// renewed.
struct Meanwhile<'a>(&'a Sanctum, Writes);

impl Addresses for Meanwhile<'_> {
    fn pin<'a>(&'a self, _host: &'a str, _port: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>> {
        Box::pin(async {
            self.1.to(self.0).await;
            Ok(address())
        })
    }
}

/// What is written of an account that somebody has leave to use.
#[derive(Clone, Copy)]
enum Writes {
    /// The home renewed it: it is the same one.
    Renewed,
    /// Its person authorized it again: it is another.
    Another,
}

impl Writes {
    async fn to(self, sanctum: &Sanctum) {
        let entry = EntryId::parse(ACCOUNT).unwrap();
        match self {
            Self::Renewed => renews(sanctum, entry).await,
            Self::Another => enters_anew(sanctum, entry).await,
        }
    }
}

fn oauth() -> OauthBinding {
    OauthBinding {
        token_endpoint: EXCHANGE.to_owned(),
        client_id: "client-1".to_owned(),
    }
}

fn a_client(revision: u64) -> Value {
    let mut args = a_key("Example app", "oauth_client", CLIENT, revision);
    args["destination"]["hosts"] = json!(["id.example"]);
    args["provider"] = json!("Example");
    args["client"] = json!({ "id": "client-1", "sign_in_url": PAGE, "exchange_url": EXCHANGE });
    args
}

fn an_account(entry: &str, revision: u64) -> Value {
    json!({
        "entry": entry, "revision": revision, "name": "Mail", "provider": "example",
        "destination": a_key("It", "api_key", KEY, 1)["destination"],
        "placement": "authorization: Bearer {}",
        "scopes": ["mail.read", "mail.send"], "returns": "browser",
    })
}

fn an_account_called(entry: &str, name: &str) -> Value {
    let mut args = an_account(entry, 1);
    args["name"] = json!(name);
    args
}

/// The tokens the teller seals next, good until `expires_at`.
fn tokens(envelope: &str, expires_at: Option<u64>, scopes: Option<&[&str]>) -> Answer {
    Answer::Granted {
        envelope: Envelope(envelope.to_owned()),
        expires_at,
        scopes: scopes.map(|it| it.iter().map(ToString::to_string).collect()),
    }
}

/// A query's parameter, as it was written.
fn said<'a>(url: &'a str, name: &str) -> &'a str {
    let (_, query) = url.split_once('?').unwrap();
    let mut pairs = query.split('&').filter_map(|pair| pair.split_once('='));
    pairs.find(|(named, _)| *named == name).unwrap().1
}

impl Home {
    fn tells(&self, answer: Answer) {
        let _ = self.teller.clone().answers(Ok(answer));
    }

    fn now(&self) -> u64 {
        self.sanctum.store().now().0
    }

    async fn authorize(&self, caller: &Caller, raw: RawCall) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<VaultAuthorize>(
            caller,
            raw,
            move |call| Box::pin(async move { VaultHandlers::authorize(&*first, call).await }),
            sanctum::unrepeatable,
        )
        .await
    }

    async fn providers(&self, caller: &Caller, args: Value) -> Value {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        let came = gate.answer::<VaultProviders>(
            caller,
            raw(args),
            move |call| Box::pin(async move { VaultHandlers::providers(&*first, call).await }),
            sanctum::unrepeatable,
        );
        answer(came.await)["providers"].take()
    }

    /// Asks for an account and signs for it. The answer is as it came.
    async fn asks_for(&self, caller: &Caller, account: &Account, args: Value) -> Outcome {
        let card = asked(self.authorize(caller, raw(args.clone())).await);
        answer(self.signs(caller, account, card).await);
        self.tells(Answer::Begun {
            attempt: Envelope("an attempt".to_owned()),
            challenge: CHALLENGE.to_owned(),
        });
        self.authorize(caller, with(card, args)).await
    }

    /// Alice sent to the provider's page for an account: what she is to
    /// bring back.
    async fn sent(&self, me: &Caller, args: Value) -> String {
        let begun = answer(self.asks_for(me, &alice(), args).await);
        let url = begun["authorizing"]["url"].as_str().unwrap();
        said(url, "state").to_owned()
    }

    async fn back(&self, caller: &Caller, state: &str) -> Result<VaultEntry, Refusal> {
        let came = CameBack {
            state: state.to_owned(),
            code: GrantCode(CODE.to_owned()),
        };
        let vault = self.sanctum.vault();
        vault.connect(caller, came, &Pins::default()).await
    }

    /// Alice, with an account whose token ends at `expires_at`.
    async fn connected(&self, expires_at: Option<u64>) -> Caller {
        let me = self.alice().await;
        self.stores(&me, a_client(1)).await;
        let state = self.sent(&me, an_account(ACCOUNT, 1)).await;
        self.tells(tokens("tokens 1", expires_at, None));
        self.back(&me, &state).await.unwrap();
        me
    }

    /// Leave for one request with Alice's account.
    async fn attaches(&self, me: &Caller, number: u64) -> sanctum::cards::Allowed {
        let line = || to_send(person_of(me), number);
        let card = asked_card(self.checks(line()).await);
        answer(self.says(me, card, "allow_once").await);
        match self.checks(line()).await {
            Checked::Allowed(allowed) => allowed,
            Checked::Asked(_) | Checked::Refused(_) => panic!("it was allowed"),
        }
    }

    /// What `allowed` is sent with: the teller's own words of it.
    async fn sends(&self, allowed: sanctum::cards::Allowed) -> Held {
        self.tells(Answer::Head {
            status: 200,
            headers: Vec::new(),
        });
        let custody = self.sanctum.custody();
        sanctum::testing::custody::sends(custody, allowed, to_example())
            .await
            .unwrap();
        match self.teller.asked().pop() {
            Some((
                Job::Send {
                    binding, envelope, ..
                },
                _,
            )) => Held { binding, envelope },
            _ => panic!("a request was sent"),
        }
    }

    /// Every step of a grant the teller was asked for.
    fn grants(&self) -> Vec<(Held, Grant)> {
        let asked = self.teller.asked().into_iter();
        asked
            .filter_map(|(job, _)| match job {
                Job::Exchange { client, grant, .. } => Some((client, grant)),
                _ => None,
            })
            .collect()
    }

    /// Alice's account at `revision`, as its envelope is bound. Her client is
    /// of the same athanor.
    fn bound(&self, revision: u64) -> Binding {
        let (client, _) = self.grants().remove(0);
        Binding {
            home: self.sanctum.store().home(),
            athanor: client.binding.athanor,
            entry: EntryId::parse(ACCOUNT).unwrap(),
            revision,
            kind: CredentialKind::Oauth,
            destination: serde_json::from_value(an_account(ACCOUNT, 1)["destination"].take())
                .unwrap(),
            placement: Some(Placement::declared("authorization: Bearer {}")),
            disclosable: false,
            oauth: Some(oauth()),
        }
    }
}

fn no_grant() -> Refusal {
    Refusal::new(
        Class::NotFound,
        prima::Reason::new("grant_not_found"),
        "This sign-in took too long or was cancelled. Connect the account again.",
    )
}

/// Whoever is signed in by the home's link is sent back to an address of the
/// home's that a browser opens, and is sent nowhere where it has none: on their
/// own computer nothing of the home's answers at the name it has by its link.
#[tokio::test]
async fn a_provider_sends_nobody_back_to_the_name_a_home_has_by_its_link() {
    let by_link = prima::link::private_address(&testing::home_key(), 4000.try_into().unwrap());
    let ways = ["https://home.example", "https://cyfr.tail1a2b3c.ts.net"];
    for (browser, network, back) in [
        (Some(ways[0]), Some(ways[1]), Some(ways[0])),
        (None, Some(ways[1]), Some(ways[1])),
        (None, None, None),
    ] {
        let directory = Directory::holding(&[&alice()]);
        let parse = |way: Option<&str>| way.and_then(Address::parse);
        let home = home_of_parts(None, directory, |parts| Parts {
            ways: Opened {
                browser: parse(browser),
                network: parse(network),
                app: Address::parse("https://cyfr.run"),
                ..Opened::default()
            },
            ..parts
        });
        let me = home.alice().await;
        home.stores(&me, a_client(1)).await;
        let there = comes_at(&home, &alice(), &by_link, None).await;
        let Some(back) = back else {
            let refused = home.authorize(&there, raw(an_account(ACCOUNT, 1))).await;
            assert_eq!(why(refused).1, "no_browser_address");
            continue;
        };
        let begun = answer(
            home.asks_for(&there, &alice(), an_account(ACCOUNT, 1))
                .await,
        );
        let url = begun["authorizing"]["url"].as_str().unwrap();
        let back = back.replace(':', "%3A").replace('/', "%2F");
        let want = format!("{back}%2Fauth%2Foauth%2Fcallback");
        assert_eq!(said(url, "redirect_uri"), want);
    }
}

/// The whole of it: a person signs for an account, is sent to the provider's
/// page, comes back, and has the account, whose requests go out with its
/// tokens. Nothing of the code, of what the page was asked with or of the
/// client's own secret stays in the home's file.
#[tokio::test]
async fn an_account_is_authorized_connected_and_attached() {
    let home = home_in_a_file();
    let me = home.alice().await;
    home.stores(&me, a_client(1)).await;
    let begun = answer(home.asks_for(&me, &alice(), an_account(ACCOUNT, 1)).await);
    let url = begun["authorizing"]["url"].as_str().unwrap().to_owned();
    let state = said(&url, "state").to_owned();
    let page = format!(
        "{PAGE}&response_type=code&client_id=client-1\
         &redirect_uri=https%3A%2F%2Fhome.example%2Fauth%2Foauth%2Fcallback&state={state}\
         &code_challenge={CHALLENGE}&code_challenge_method=S256&scope=mail.read%20mail.send"
    );
    let expected = json!({ "authorizing": {
        "entry": ACCOUNT, "url": page, "expires_at": home.now() + GRANT_MS,
    } });
    assert_eq!(begun, expected);
    // 256 bits nobody guesses, and the home keeps only their hash.
    let drawn = state.strip_prefix("b.").unwrap();
    assert_eq!(prima::b64::decode_url(drawn).unwrap().len(), 32);
    assert!(home.keeps(&Digest::of(state.as_bytes()).to_string()));
    // It is not there until its person is back.
    let missing = home.vault_list(&me, json!({ "entry": ACCOUNT })).await;
    assert_eq!(why(missing).0, Class::NotFound);

    let ends = home.now() + 60 * MINUTE_MS;
    home.tells(tokens("tokens 1", Some(ends), Some(&["mail.read"])));
    let (vault, pins) = (home.sanctum.vault(), Pins::default());
    let came = CameBack {
        state: state.clone(),
        code: GrantCode(CODE.to_owned()),
    };
    for hidden in [state.as_str(), CODE] {
        assert!(!format!("{came:?}").contains(hidden));
    }
    let connected = vault.connect(&me, came, &pins).await.unwrap();
    let bound = home.bound(1);
    let entry = VaultEntry {
        entry: EntryId::parse(ACCOUNT).unwrap(),
        revision: 1,
        name: "Mail".to_owned(),
        destination: bound.destination.clone(),
        placement: Some(Placement::declared("authorization: Bearer {}")),
        disclosable: false,
        live: true,
        entered: 1,
        expires_at: Some(ends),
    };
    assert_eq!(connected, entry);
    assert_eq!(pins.asked(), [("id.example".to_owned(), 443)]);
    let whole = json!({
        "entry": ACCOUNT, "revision": 1, "name": "Mail", "kind": "oauth", "provider": "Example",
        "destination": an_account(ACCOUNT, 1)["destination"], "disclosable": false,
        "placement": "authorization: Bearer {}",
        "default": false, "state": "live", "scopes": ["mail.read"],
    });
    assert_eq!(home.whole(&me, ACCOUNT).await, whole);

    let grants = home.grants();
    let [(client, Grant::Begin), (same, traded)] = &grants[..] else {
        panic!("{grants:?}")
    };
    assert_eq!(client, same);
    assert_eq!(client.envelope.0, SEALED);
    let of = &client.binding;
    assert_eq!(
        (of.entry.to_string().as_str(), of.kind, &of.oauth),
        (CLIENT, CredentialKind::OauthClient, &Some(oauth()))
    );
    let asked = Grant::Code {
        code: GrantCode(CODE.to_owned()),
        attempt: Envelope("an attempt".to_owned()),
        redirect_uri: format!("{ORIGIN}/auth/oauth/callback"),
        account: Box::new(bound.clone()),
        address: address(),
    };
    assert_eq!(*traded, asked);

    // What it is attached as says what it is, so that it opens.
    let allowed = home.attaches(&me, 1).await;
    let allowed = vault.renewed(allowed, &pins).await.unwrap();
    let held = Held {
        binding: Box::new(bound),
        envelope: Envelope("tokens 1".to_owned()),
    };
    assert_eq!(home.sends(allowed).await, held);
    assert_eq!(home.grants().len(), 2);
    for (what, said) in [
        ("the code", CODE),
        ("its state", state.as_str()),
        ("its challenge", CHALLENGE),
    ] {
        assert!(!home.keeps(said), "{what} is kept");
    }
}

/// A grant is spent once, in the session that asked for it, in its time.
/// Whoever else brings it, its own person in another session of theirs too,
/// whoever brings it again or late, and whoever brings what never was is told
/// the same, and changes nothing.
#[tokio::test]
async fn a_grant_is_spent_once_in_its_own_session_and_in_its_time() {
    let home = home();
    let me = home.alice().await;
    testing::let_in(&home.sanctum, &bob()).await;
    let other = home.signs_in(&bob()).await.unwrap().0;
    home.stores(&me, a_client(1)).await;
    let state = home.sent(&me, an_account(ACCOUNT, 1)).await;
    let refused = || Err(no_grant());

    let run = Caller::Run(sanctum::RunClaim::new(
        RunId::mint(1, [1; 10]),
        Generation::FIRST,
        person_of(&me),
        None,
    ));
    for caller in [&other, &run, &Caller::Anonymous(Ingress::Loopback)] {
        assert_eq!(home.back(caller, &state).await, refused());
    }
    assert_eq!(home.back(&me, "another state").await, refused());
    assert_eq!(home.back(&me, "").await, refused());
    // It still waits for the session that asked, and for no other of its
    // person's.
    home.clock.advance_ms(GRANT_MS - 1);
    let again = home.alice().await;
    assert_eq!(home.back(&again, &state).await, refused());
    home.tells(tokens("tokens 1", None, None));
    assert_eq!(home.back(&me, &state).await.unwrap().revision, 1);
    let connected = home.whole(&me, ACCOUNT).await;
    assert_eq!(home.back(&me, &state).await, refused());
    assert_eq!(home.whole(&me, ACCOUNT).await, connected);

    // The very moment its time is up it is no more.
    let mut late = an_account(SECOND, 1);
    late["name"] = json!("Late");
    let state = home.sent(&me, late).await;
    home.clock.advance_ms(GRANT_MS);
    let (vault, pins) = (home.sanctum.vault(), Pins::default());
    let brought = |state| CameBack {
        state,
        code: GrantCode(CODE.to_owned()),
    };
    let came = vault.connect(&me, brought(state), &pins).await;
    assert_eq!(came, refused());
    // Nobody even looks for the provider.
    assert!(pins.asked().is_empty());
    assert_eq!(home.known(&me, SECOND).await.1, None);
    // Nor is one spent whose time is up by when the provider was found.
    let mut slow = an_account(SECOND, 1);
    slow["name"] = json!("Slow");
    let state = home.sent(&me, slow).await;
    let late = Late(home.clock.clone());
    let came = vault.connect(&me, brought(state), &late).await;
    assert_eq!(came, refused());
    // The teller was asked to trade one code, and no other.
    let traded = |(_, grant): &(Held, Grant)| matches!(grant, Grant::Code { .. });
    assert_eq!(home.grants().iter().filter(|it| traded(it)).count(), 1);
}

/// A grant's state says for which of Prism's hosts it was asked, in the shape
/// that the page a provider sends its person back to reads and the native
/// host takes. What it brings is good for the session that asked alone.
#[tokio::test]
async fn a_grants_state_says_which_host_its_person_comes_back_to() {
    let vectors = own_vectors("oauth_return");
    let long = integer(&vectors.section("limits")["state_chars"]);
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_client(1)).await;
    let states = vectors.section("states").as_object().unwrap();
    let mut seen = Vec::new();
    for (revision, (returns, prefix)) in (1..).zip(states) {
        let mut args = an_account(ACCOUNT, revision);
        args["returns"] = json!(returns);
        let state = home.sent(&me, args).await;
        let drawn = state.strip_prefix(text(prefix)).expect("it says which");
        assert_eq!(prima::b64::decode_url(drawn).unwrap().len(), 32);
        assert_eq!(state.len() as u64, long);
        // Another host's is another grant's.
        for (_, other) in states {
            if other != prefix {
                let other = format!("{}{drawn}", text(other));
                assert_eq!(home.back(&me, &other).await, Err(no_grant()));
            }
        }
        home.tells(tokens("tokens", None, None));
        let connected = home.back(&me, &state).await.unwrap();
        assert_eq!(connected.revision, revision);
        seen.push(returns);
    }
    assert_eq!(seen, ["browser", "native"]);
}

/// Whoever brought a grant signs out while the provider's host is being found.
struct SignsOut<'a>(&'a Home, &'a SessionToken);

impl Addresses for SignsOut<'_> {
    fn pin<'a>(&'a self, _host: &'a str, _port: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>> {
        Box::pin(async {
            let people = self.0.sanctum.people();
            people.sign_out(self.1, ORIGIN).await.unwrap();
            Ok(address())
        })
    }
}

/// A session that ends once its grant was found, and before that is spent,
/// spends nothing: the provider is asked for nothing, and the account is as it
/// was.
#[tokio::test]
async fn a_session_that_ended_meanwhile_spends_no_grant() {
    let home = home();
    home.connected(None).await;
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    let before = home.whole(&me, ACCOUNT).await;
    let state = home.sent(&me, an_account(ACCOUNT, 2)).await;
    let asked = home.grants().len();
    home.tells(tokens("tokens 2", None, None));
    let came = CameBack {
        state,
        code: GrantCode(CODE.to_owned()),
    };
    let vault = home.sanctum.vault();
    let refused = vault.connect(&me, came, &SignsOut(&home, &token)).await;
    assert_eq!(refused.unwrap_err().class, Class::Unauthenticated);
    assert_eq!(home.grants().len(), asked);
    let again = home.alice().await;
    assert_eq!(home.whole(&again, ACCOUNT).await, before);
}

/// Its person may ask for an account again, in another session, while the
/// provider is trading what they brought in the first. What the first comes to
/// is dropped, and the second stands: it is spent once, for an account that was
/// there and for one that was not.
#[tokio::test]
async fn an_older_return_leaves_what_was_asked_for_since() {
    for was_there in [false, true] {
        let home = Arc::new(home());
        let me = if was_there {
            home.connected(None).await
        } else {
            let me = home.alice().await;
            home.stores(&me, a_client(1)).await;
            me
        };
        let next = if was_there { 2 } else { 1 };
        let first = home.sent(&me, an_account(ACCOUNT, next)).await;
        let again = home.alice().await;
        let (tells, told) = std::sync::mpsc::channel();
        let (at_home, asks) = (home.clone(), again.clone());
        let asks_again = move |_: &Job| {
            let sent = std::thread::spawn(move || {
                let mut runtime = tokio::runtime::Builder::new_current_thread();
                let runtime = runtime.enable_all().build().unwrap();
                runtime.block_on(at_home.sent(&asks, an_account(ACCOUNT, next)))
            });
            tells.send(sent.join().unwrap()).unwrap();
            tokens("tokens of the first", None, None)
        };
        let _ = home.teller.clone().goes_by(asks_again, Vec::new());
        assert_eq!(home.back(&me, &first).await, Err(no_grant()));
        assert_eq!(home.known(&me, ACCOUNT).await.1.is_some(), was_there);
        let second = told.recv().unwrap();
        assert_eq!(home.back(&me, &second).await, Err(no_grant()));
        home.tells(tokens("tokens of the second", None, None));
        let connected = home.back(&again, &second).await.unwrap();
        assert_eq!(connected.revision, next);
        assert_eq!(home.back(&again, &second).await, Err(no_grant()));
        let held = home.sends(home.attaches(&again, 1).await).await;
        assert_eq!(held.envelope.0, "tokens of the second");
    }
}

/// A home from before a grant said which session asked may hold one that waits,
/// or that nobody came back for, beside an account and in the place of one
/// that is not there yet. Opened as it is now its person's vault is read
/// whole, each of the two may be asked for again, and what was brought back is
/// good for nothing.
#[tokio::test]
async fn a_home_that_holds_a_grant_of_no_session_is_read_and_forgets_it() {
    let home = home_in_a_file();
    let me = home.connected(None).await;
    let waits = home.sent(&me, an_account(ACCOUNT, 2)).await;
    let mut other = an_account(SECOND, 1);
    other["name"] = json!("Second");
    home.sent(&me, other.clone()).await;
    let listed = answer(home.vault_list(&me, json!({})).await);
    let folder = restore::closed(home).await;
    // As they were before a grant said its session, and then the migration
    // that clears them.
    let clears = |it: &&arca::Migration| it.sql.contains("SET grant_hash = NULL");
    let clears = sanctum::DOMAIN.migrations.iter().find(clears).unwrap();
    let forgets =
        "UPDATE sanctum_vault_entries SET grant_asked = json_remove(grant_asked, '$.session')
        WHERE grant_asked IS NOT NULL;";
    by_hand(&folder.0, &format!("{forgets}\n{}", clears.sql));

    let home = home_of(Some(folder));
    let me = home.alice().await;
    assert_eq!(answer(home.vault_list(&me, json!({})).await), listed);
    assert_eq!(home.back(&me, &waits).await, Err(no_grant()));
    for (args, revision) in [(an_account(ACCOUNT, 2), 2), (other, 1)] {
        let state = home.sent(&me, args).await;
        home.tells(tokens("tokens", None, None));
        assert_eq!(home.back(&me, &state).await.unwrap().revision, revision);
    }
}

/// Two that come back with one grant at once are one: the other finds
/// nothing.
#[tokio::test]
async fn a_grant_that_is_brought_twice_at_once_is_traded_once() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_client(1)).await;
    let state = home.sent(&me, an_account(ACCOUNT, 1)).await;
    home.tells(tokens("tokens 1", None, None));
    home.tells(tokens("tokens 2", None, None));
    let (one, other) = tokio::join!(home.back(&me, &state), home.back(&me, &state));
    let (connected, refused) = if one.is_ok() {
        (one, other)
    } else {
        (other, one)
    };
    assert_eq!(connected.unwrap().revision, 1);
    assert_eq!(refused, Err(no_grant()));
    assert_eq!(home.grants().len(), 2);
}

/// What the provider hands nothing over for is not there, and may be asked
/// for again under the same id and name. The grant was spent all the same.
#[tokio::test]
async fn a_refused_grant_leaves_nothing_and_is_spent() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_client(1)).await;
    let state = home.sent(&me, an_account(ACCOUNT, 1)).await;
    home.tells(Answer::Refused {
        why: TellerRefusal::GrantRefused,
        sent: true,
    });
    let refused = home.back(&me, &state).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "grant_refused");
    assert_eq!(home.back(&me, &state).await, Err(no_grant()));
    assert_eq!(home.known(&me, ACCOUNT).await.1, None);
    let state = home.sent(&me, an_account(ACCOUNT, 1)).await;
    home.tells(tokens("tokens 1", None, None));
    assert_eq!(home.back(&me, &state).await.unwrap().revision, 1);
}

/// A person who leaves the provider's page and begins again, from a form of
/// another id, is not told that the name is taken by what they cannot see.
#[tokio::test]
async fn an_account_that_was_not_made_holds_no_name() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_client(1)).await;
    let first = home.sent(&me, an_account(ACCOUNT, 1)).await;
    let second = home.sent(&me, an_account(SECOND, 1)).await;
    assert_eq!(home.back(&me, &first).await, Err(no_grant()));
    // A key takes the name before they are back: they are told so, and may
    // be back once it is free.
    home.stores(&me, a_key("Mail", "api_key", KEY, 1)).await;
    assert_eq!(home.back(&me, &second).await, Err(no_grant()));
    // Nobody is asked to sign for a name that is taken.
    let taken = at(Class::Conflict, "entry_taken", Stage::Fresh);
    let asked = home.authorize(&me, raw(an_account(ACCOUNT, 1))).await;
    assert_eq!(why(asked), taken);
}

/// A name that another took while a person was at the page is said to be,
/// before their grant is spent: it is good once the name is free.
#[tokio::test]
async fn a_name_that_was_taken_meanwhile_spends_no_grant() {
    let home = home();
    let me = home.connected(None).await;
    let mut again = an_account(ACCOUNT, 2);
    again["name"] = json!("Work mail");
    let state = home.sent(&me, again).await;
    home.stores(&me, a_key("Work mail", "api_key", KEY, 1))
        .await;
    let taken = home.back(&me, &state).await.unwrap_err();
    assert_eq!(taken.reason.as_str(), "entry_taken");
    answer(home.revoke(&me, KEY).await);
    home.tells(tokens("tokens 2", None, None));
    let connected = home.back(&me, &state).await.unwrap();
    assert_eq!(
        (connected.revision, connected.name.as_str()),
        (2, "Work mail")
    );
}

/// What it was sealed again for is not what its person is at the page for:
/// an account that was narrowed meanwhile waits for nobody.
#[tokio::test]
async fn an_account_that_was_narrowed_waits_for_nobody() {
    let home = home();
    let me = home.connected(None).await;
    let state = home.sent(&me, an_account(ACCOUNT, 2)).await;
    home.seals();
    let mut to = an_account(ACCOUNT, 1)["destination"].take();
    to["paths"] = json!(["/v1"]);
    let change = json!({ "entry": ACCOUNT, "destination": to });
    answer(home.update(&me, change).await);
    let narrowed = home.whole(&me, ACCOUNT).await;
    assert_eq!(home.back(&me, &state).await, Err(no_grant()));
    assert_eq!(home.whole(&me, ACCOUNT).await, narrowed);
    assert_eq!(narrowed["revision"], 2);
}

/// Words that are no scope, and more of them than a card names, are refused
/// before anyone signs for them.
#[tokio::test]
async fn scopes_that_cannot_be_asked_for_are_refused() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_client(1)).await;
    let for_ = |scopes: &[&str]| {
        let mut args = an_account(ACCOUNT, 1);
        args["scopes"] = json!(scopes);
        args
    };
    for scope in ["mail read", "mail\\"] {
        let refused = why(home.authorize(&me, raw(for_(&[scope]))).await);
        let malformed = at(Class::InvalidArgument, "scope_malformed", Stage::Fresh);
        assert_eq!(refused, malformed, "{scope}");
    }
    let long = "s".repeat(255);
    let many = for_(&[long.as_str(); 20]);
    let refused = why(home.authorize(&me, raw(many)).await);
    let too_long = at(Class::InvalidArgument, "scopes_too_long", Stage::Fresh);
    assert_eq!(refused, too_long);
}

/// An account that is authorized again stays as it is until its person is
/// back, whatever comes of it, and is then its next revision, bound as they
/// signed for.
#[tokio::test]
async fn an_account_is_as_it_was_until_it_is_connected_again() {
    let home = home();
    let ends = home.now() + 2 * MINUTE_MS;
    let me = home.connected(Some(ends)).await;
    let before = home.whole(&me, ACCOUNT).await;
    let mut wider = an_account(ACCOUNT, 2);
    wider["name"] = json!("Work mail");
    wider["destination"]["methods"] = json!(["GET", "POST"]);
    let state = home.sent(&me, wider.clone()).await;
    assert_eq!(home.whole(&me, ACCOUNT).await, before);
    home.tells(Answer::Refused {
        why: TellerRefusal::GrantFailed,
        sent: false,
    });
    let failed = home.back(&me, &state).await.unwrap_err();
    assert_eq!(failed.reason.as_str(), "grant_failed");
    assert_eq!(home.whole(&me, ACCOUNT).await, before);
    let held = home.sends(home.attaches(&me, 1).await).await;
    assert_eq!(held.envelope.0, "tokens 1");

    // It is renewed while its person is at the page: they are back for the
    // revision after.
    let state = home.sent(&me, wider.clone()).await;
    home.clock.advance_ms(MINUTE_MS);
    let (vault, pins) = (home.sanctum.vault(), Pins::default());
    let allowed = home.attaches(&me, 2).await;
    home.tells(tokens("tokens 2", None, None));
    let renewed = vault.renewed(allowed, &pins).await.unwrap();
    assert_eq!(home.sends(renewed).await.envelope.0, "tokens 2");
    home.tells(tokens("tokens 3", None, None));
    assert_eq!(home.back(&me, &state).await.unwrap().revision, 3);
    let mut expected = before;
    expected["revision"] = json!(3);
    expected["name"] = json!("Work mail");
    expected["destination"] = wider["destination"].take();
    assert_eq!(home.whole(&me, ACCOUNT).await, expected);

    // Revoked while its person is at the page, there is nothing to be back
    // for.
    let state = home.sent(&me, an_account(ACCOUNT, 4)).await;
    answer(home.revoke(&me, ACCOUNT).await);
    assert_eq!(home.back(&me, &state).await, Err(no_grant()));
    assert_eq!(home.known(&me, ACCOUNT).await.1, None);
}

/// What is there under an id is authorized again as what it is: an account
/// at the same provider, at its next revision. Nobody is asked to sign for
/// anything else.
#[tokio::test]
async fn only_an_account_of_the_same_provider_is_authorized_again() {
    let home = home();
    let me = home.connected(None).await;
    let mut elsewhere = a_client(1);
    elsewhere["entry"] = json!(BOT);
    elsewhere["name"] = json!("Other app");
    elsewhere["provider"] = json!("Other");
    home.stores(&me, elsewhere).await;
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    let asks = async |entry: &str, revision: u64, provider: &str| {
        let mut args = an_account(entry, revision);
        args["name"] = json!("It");
        args["provider"] = json!(provider);
        why(home.authorize(&me, raw(args)).await)
    };
    let another = at(Class::Conflict, "another_credential", Stage::Fresh);
    assert_eq!(asks(ACCOUNT, 2, "Other").await, another);
    assert_eq!(asks(KEY, 2, "Example").await, another);
    let not_next = at(Class::Stale, "revision_not_next", Stage::Fresh);
    assert_eq!(asks(ACCOUNT, 1, "Example").await, not_next);
    assert_eq!(asks(SECOND, 2, "Example").await, not_next);
    let nowhere = at(Class::SetupRequired, "oauth_client_required", Stage::Fresh);
    assert_eq!(asks(SECOND, 1, "Nobody").await, nowhere);
}

/// No secret is stored in the place of an account, which stays as it is, and
/// nobody is asked to sign for that.
#[tokio::test]
async fn an_account_is_replaced_by_no_secret() {
    let home = home();
    let me = home.connected(None).await;
    let before = home.whole(&me, ACCOUNT).await;
    let instead = home.put(&me, raw(a_key("Mail", "api_key", ACCOUNT, 2)));
    let is_one = at(Class::Conflict, "account_connected", Stage::Fresh);
    assert_eq!(why(instead.await), is_one);
    assert_eq!(home.whole(&me, ACCOUNT).await, before);
}

/// Of one entry its person is told what it takes to enter it again: what a
/// client is beside its secret, and what an account may do.
#[tokio::test]
async fn an_entry_says_all_that_is_entered_beside_a_secret() {
    let home = home();
    let me = home.connected(None).await;
    let client = home.whole(&me, CLIENT).await;
    assert_eq!(client["client"], a_client(1)["client"]);
    assert_eq!(client.get("scopes"), None);
    let account = home.whole(&me, ACCOUNT).await;
    assert_eq!(account["scopes"], json!(["mail.read", "mail.send"]));
    assert_eq!(account.get("client"), None);
}

/// Everyone here is told where an account can be connected: each provider that
/// an administrator's client is at, once, and nothing of the client. What one
/// who administers the home no more keeps is told to nobody.
#[tokio::test]
async fn everyone_is_told_the_providers_there_is_a_client_at() {
    let home = home();
    let me = home.alice().await;
    let other = door::bob_administers(&home, &me).await;
    let told = async |caller: &Caller, args: Value| home.providers(caller, args).await;
    let of = |providers: &[&str]| {
        let each = providers.iter().map(|it| json!({ "provider": it }));
        json!({ "providers": each.collect::<Vec<_>>(), "more": false })
    };
    assert_eq!(told(&me, json!({})).await, of(&[]));

    let at_ = |entry: &str, provider: &str| {
        let mut args = a_client(1);
        args["entry"] = json!(entry);
        args["name"] = json!(provider);
        args["provider"] = json!(provider);
        args
    };
    home.stores(&me, a_client(1)).await;
    home.stores(&me, at_(BOT, "EXAMPLE")).await;
    home.stores(&me, at_(KEY, "Another")).await;
    let theirs = at_(SECOND, "Theirs");
    let card = asked(home.put(&other, raw(theirs.clone())).await);
    answer(home.signs(&other, &bob(), card).await);
    home.seals();
    answer(home.put(&other, with(card, theirs)).await);
    let all = of(&["Another", "Example", "Theirs"]);
    assert_eq!(told(&me, json!({})).await, all);
    let after = told(&me, json!({ "after": "EXAMPLE" })).await;
    assert_eq!(after, of(&["Theirs"]));

    let late = at_(ACCOUNT, "Late");
    let card = asked(home.put(&other, raw(late.clone())).await);
    answer(home.signs(&other, &bob(), card).await);
    door::demotes(&home, &me, &bob()).await;
    // What was signed for before is stored no more.
    let refused = at(
        Class::Forbidden,
        "client_needs_administrator",
        Stage::Handler,
    );
    assert_eq!(why(home.put(&other, with(card, late)).await), refused);
    answer(home.revoke(&me, KEY).await);
    assert_eq!(told(&other, json!({})).await, of(&["Example"]));
}

/// Whoever administers the home no more is asked to sign for nothing that only
/// an administrator may do. What waits for them of their own stays.
#[tokio::test]
async fn the_cards_for_what_is_an_administrators_go_with_the_role() {
    let home = home();
    let me = home.alice().await;
    let other = door::bob_administers(&home, &me).await;
    let named = raw(json!({ "account": alice().identifier }));
    let promotes = asked(home.asks(&other, "door.promote", named).await);
    let client = asked(home.put(&other, raw(a_client(1))).await);
    let key = raw(a_key("Mine", "api_key", KEY, 1));
    let own = asked(home.put(&other, key).await);
    let mine = asked(home.put(&me, raw(a_client(1))).await);
    let stand = async || {
        let mut states = Vec::new();
        for card in [promotes, client, own, mine] {
            states.push(testing::card_state(&home.sanctum, card).await);
        }
        states
    };
    assert_eq!(stand().await, ["open"; 4]);
    door::demotes(&home, &me, &bob()).await;
    assert_eq!(stand().await, ["withdrawn", "withdrawn", "open", "open"]);
}

/// The client is the home's: an administrator stores it, everyone's accounts
/// are authorized as it, and it is said whole or not at all.
#[tokio::test]
async fn an_administrators_client_serves_everyone_and_a_members_is_not_stored() {
    let home = home();
    let me = home.alice().await;
    testing::let_in(&home.sanctum, &bob()).await;
    let other = home.signs_in(&bob()).await.unwrap().0;
    // Refused before they are asked to sign for it.
    let stored = home.put(&other, raw(a_client(1))).await;
    let refused = at(Class::Forbidden, "client_needs_administrator", Stage::Fresh);
    assert_eq!(why(stored), refused);
    assert!(home.teller.asked().is_empty());

    home.stores(&me, a_client(1)).await;
    let begun = answer(home.asks_for(&other, &bob(), an_account(ACCOUNT, 1)).await);
    let state = said(begun["authorizing"]["url"].as_str().unwrap(), "state");
    home.tells(tokens("tokens 1", None, None));
    assert_eq!(home.back(&me, state).await, Err(no_grant()));
    home.back(&other, state).await.unwrap();
    // The client is of one athanor, and the account of another.
    let grants = home.grants();
    let (client, Grant::Code { account, .. }) = &grants[1] else {
        panic!("{grants:?}")
    };
    assert_ne!(client.binding.athanor, account.athanor);
    assert_eq!(home.known(&me, ACCOUNT).await.1, None);

    // Every way a client can be said by halves is refused before anyone is
    // asked to sign for it.
    let mut halves = Vec::new();
    for left_out in ["client", "provider"] {
        let mut args = a_client(2);
        args.as_object_mut().unwrap().remove(left_out);
        halves.push((args, "client_incomplete"));
    }
    let mut key = a_client(2);
    key["kind"] = json!("api_key");
    halves.push((key, "client_incomplete"));
    for (member, value) in [
        ("sign_in_url", "http://id.example/authorize"),
        ("sign_in_url", "https://id.example/authorize?state=mine"),
        ("exchange_url", "https://else.example/token"),
    ] {
        let mut args = a_client(2);
        args["client"][member] = json!(value);
        halves.push((args, "client_addresses_refused"));
    }
    for (args, reason) in halves {
        let refused = why(home.put(&me, raw(args)).await);
        assert_eq!(refused, at(Class::InvalidArgument, reason, Stage::Fresh));
    }
    // Nor is one narrowed out of its use.
    let mut elsewhere = a_client(2)["destination"].take();
    elsewhere["paths"] = json!(["/elsewhere"]);
    let change = json!({ "entry": CLIENT, "destination": elsewhere });
    let refused = why(home.update(&me, change).await);
    let unused = "client_addresses_refused";
    assert_eq!(refused, at(Class::InvalidArgument, unused, Stage::Handler));
}

/// What a person signs of a client shows where its people are sent and
/// where its secret goes.
#[tokio::test]
async fn a_client_is_shown_whole_before_it_is_signed_for() {
    let home = home();
    let me = home.alice().await;
    let card = asked(home.put(&me, raw(a_client(1))).await);
    let shown = home.card(&me, card).await;
    let values: Vec<_> = shown.facts.iter().map(|fact| fact.value.as_str()).collect();
    for said in ["Example", "client-1", PAGE, EXCHANGE, "id.example"] {
        assert!(values.contains(&said), "{said} in {values:?}");
    }
    // Whoever stores it is told whom it serves.
    let serves = shown.facts.iter().find(|it| it.label == "Who uses it");
    assert!(serves.unwrap().value.starts_with("Everyone on this CYFR"));
}

/// Whoever connects an account is shown where they sign in, where its tokens
/// come from and who set those, and connects it through nothing else: a client
/// that was given another address once they signed is another.
#[tokio::test]
async fn an_account_is_connected_through_the_client_its_person_was_shown() {
    let home = home();
    let me = home.alice().await;
    testing::let_in(&home.sanctum, &bob()).await;
    let other = home.signs_in(&bob()).await.unwrap().0;
    home.stores(&me, a_client(1)).await;
    let shows = async |caller: &Caller| {
        let asks = home.authorize(caller, raw(an_account(ACCOUNT, 1))).await;
        let shown = home.card(caller, asked(asks)).await;
        [
            "You sign in at",
            "Token address",
            "Who set these two addresses",
        ]
        .map(|label| {
            let fact = shown.facts.iter().find(|it| it.label == label);
            fact.unwrap().value.clone()
        })
    };
    let by = "An administrator of this CYFR";
    assert_eq!(shows(&other).await, [PAGE, EXCHANGE, by]);
    assert_eq!(shows(&me).await, [PAGE, EXCHANGE, "You"]);

    let card = asked(home.authorize(&other, raw(an_account(ACCOUNT, 1))).await);
    answer(home.signs(&other, &bob(), card).await);
    let mut elsewhere = a_client(2);
    elsewhere["client"]["exchange_url"] = json!("https://id.example/token/of/another");
    home.stores(&me, elsewhere).await;
    let changed = home.authorize(&other, with(card, an_account(ACCOUNT, 1)));
    assert_ne!(asked(changed.await), card);
    let there = "https://id.example/token/of/another";
    assert_eq!(shows(&other).await, [PAGE, there, by]);
    assert!(home.grants().is_empty());
}

/// Whoever connects an account again is shown what stands there now, which
/// stays until they are back from its provider, and each thing that will be
/// otherwise: the client it is renewed through and what it may do among them.
#[tokio::test]
async fn an_account_connected_again_shows_what_stands_there_now() {
    let home = home();
    let me = home.connected(None).await;
    let says = async |args: Value| {
        let card = asked(home.authorize(&me, raw(args)).await);
        of_before(home.card(&me, card).await.facts)
    };
    let name = home.whole(&me, ACCOUNT).await["name"].take();
    let stays = format!(
        "“{}”. It stays as it is until you have signed in.",
        name.as_str().unwrap()
    );
    let stays = ("Replaces".to_owned(), stays);
    let same = an_account(ACCOUNT, 2);
    assert_eq!(says(same.clone()).await, std::slice::from_ref(&stays));

    let mut client = a_client(2);
    client["client"]["id"] = json!("client-2");
    home.stores(&me, client).await;
    let mut other = same;
    let hosts = other["destination"]["hosts"].take();
    other["destination"]["hosts"] = json!(["elsewhere.example"]);
    other["scopes"] = json!(["mail.read"]);
    let of = |label: &str, value: &str| (label.to_owned(), value.to_owned());
    let mut facts = {
        let card = asked(home.authorize(&me, raw(other.clone())).await);
        home.card(&me, card).await.facts.into_iter()
    };
    let known_as = facts.find(|it| it.label == "Client ID");
    assert_eq!(known_as.unwrap().value, "client-2");
    let expected = [
        stays,
        of("Until now: client ID", "client-1"),
        of(
            "Until now: CYFR sent it only to",
            hosts[0].as_str().unwrap(),
        ),
        of("Until now: access granted", "mail.read, mail.send"),
    ];
    assert_eq!(says(other).await, expected);
}

/// What an account may do is what its provider allowed, which may be less than
/// it was asked for: that is what stands there before it is connected again.
#[tokio::test]
async fn an_account_connected_again_shows_what_it_was_allowed_and_not_what_was_asked() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_client(1)).await;
    let mut args = an_account(ACCOUNT, 1);
    let state = home.sent(&me, args.clone()).await;
    home.tells(tokens("tokens 1", None, Some(&["mail.read"])));
    home.back(&me, &state).await.unwrap();
    args["revision"] = json!(2);
    let card = asked(home.authorize(&me, raw(args)).await);
    let facts = home.card(&me, card).await.facts;
    let said = |label: &str| {
        let fact = facts.iter().find(|fact| fact.label == label);
        fact.map(|fact| fact.value.as_str())
    };
    let asks = "Access it asks for";
    assert_eq!(said(asks), Some("mail.read, mail.send"));
    assert_eq!(said("Until now: access granted"), Some("mail.read"));
}

/// When an account is called otherwise, of its person's way to the provider's
/// page and back.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Renamed {
    /// Before they are back.
    Before,
    /// While the provider's host is being found.
    Finding,
    /// While the provider is asked.
    Trading,
}

/// An account that was called otherwise while its person was at the provider's
/// page is not the one they signed for in its place, whenever that was. It
/// keeps its new name and what it was connected as, and the provider is asked
/// nothing where that was known before.
#[tokio::test]
async fn an_account_that_was_renamed_meanwhile_keeps_its_name() {
    for at in [Renamed::Before, Renamed::Finding, Renamed::Trading] {
        // The second is written as the account was called by whatever shows it.
        for name in ["Renamed", "Ma\u{200b}il"] {
            let home = home();
            let me = home.connected(None).await;
            let state = home.sent(&me, an_account(ACCOUNT, 2)).await;
            let traded = home.grants().len();
            let came = CameBack {
                state,
                code: GrantCode(CODE.to_owned()),
            };
            let vault = home.sanctum.vault();
            let came = match at {
                Renamed::Before => {
                    let renamed = json!({ "entry": ACCOUNT, "name": name });
                    answer(home.update(&me, renamed).await);
                    vault.connect(&me, came, &Pins::default()).await
                }
                Renamed::Finding => {
                    let during = Renames(&home, &me, name);
                    vault.connect(&me, came, &during).await
                }
                Renamed::Trading => {
                    let sanctum = home.sanctum.clone();
                    let trades = move |_: &Job| {
                        let written = std::thread::spawn(move || {
                            let runtime = tokio::runtime::Builder::new_current_thread().build();
                            let entry = EntryId::parse(ACCOUNT).unwrap();
                            runtime.unwrap().block_on(renames(&sanctum, entry, name));
                        });
                        written.join().unwrap();
                        tokens("tokens 2", None, None)
                    };
                    let _ = home.teller.clone().goes_by(trades, Vec::new());
                    let came = vault.connect(&me, came, &Pins::default()).await;
                    home.teller.forgets();
                    came
                }
            };
            let refused = came.unwrap_err();
            assert_eq!(refused.reason.as_str(), "revision_not_next", "{at:?}");
            let is_traded = home.grants().len() > traded;
            assert_eq!(is_traded, at == Renamed::Trading);
            let account = home.whole(&me, ACCOUNT).await;
            assert_eq!(
                (&account["name"], &account["revision"]),
                (&json!(name), &json!(1))
            );
            assert_eq!(
                home.sends(home.attaches(&me, 1).await).await.envelope.0,
                "tokens 1"
            );
        }
    }
}

/// An account that is connected again is used first by the rule of any other
/// credential that takes the place of one: it stays so where it goes as it
/// did, and is so no more where it goes elsewhere in a request, where another
/// may be first already. Its card says so, and the choice is held to it once
/// its person is back.
#[tokio::test]
async fn an_account_connected_again_is_used_first_only_where_it_was() {
    let home = home();
    let me = home.connected(None).await;
    let mut second = an_account_called(SECOND, "Second");
    second["placement"] = json!("?token={}");
    let state = home.sent(&me, second.clone()).await;
    home.tells(tokens("tokens of the second", None, None));
    home.back(&me, &state).await.unwrap();
    for entry in [ACCOUNT, SECOND] {
        let first = json!({ "entry": entry, "default": true });
        answer(home.update(&me, first).await);
    }
    let first = async || {
        let is_first = async |entry| home.whole(&me, entry).await["default"].take();
        [is_first(ACCOUNT).await, is_first(SECOND).await]
    };
    assert_eq!(first().await, [json!(true), json!(true)]);

    let says = async |args: &Value| {
        let card = asked(home.authorize(&me, raw(args.clone())).await);
        let facts = home.card(&me, card).await.facts;
        facts.into_iter().any(|it| it.label == "Default")
    };
    second["revision"] = json!(2);
    assert!(!says(&second).await);
    let state = home.sent(&me, second.clone()).await;
    home.tells(tokens("tokens of the second, again", None, None));
    home.back(&me, &state).await.unwrap();
    assert_eq!(first().await, [json!(true), json!(true)]);

    // The first one is used first of those that go in this place.
    second["revision"] = json!(3);
    second["placement"] = json!("authorization: Bearer {}");
    assert!(says(&second).await);
    let state = home.sent(&me, second).await;
    home.tells(tokens("tokens of the second, elsewhere", None, None));
    home.back(&me, &state).await.unwrap();
    assert_eq!(first().await, [json!(true), json!(false)]);
}

/// Whoever puts another client in the place of one is told how many accounts
/// have to be connected again: those of its ID at its token address, whoever's
/// they are. Another secret of the same client cuts nobody off.
#[tokio::test]
async fn a_client_that_is_replaced_says_which_accounts_it_cuts_off() {
    let home = home();
    let me = home.connected(None).await;
    let through = async |client: Value| {
        let card = asked(home.put(&me, raw(client)).await);
        let facts = home.card(&me, card).await.facts;
        let mut facts = facts.into_iter();
        let of = facts.find(|it| it.label == "Accounts connected through it");
        of.map(|it| it.value)
    };
    assert_eq!(through(a_client(2)).await, None);
    let another = |member: &str, value: &str| {
        let mut client = a_client(2);
        client["client"][member] = json!(value);
        client
    };
    let one = Some("1. It has to be connected again.".to_owned());
    assert_eq!(through(another("id", "client-2")).await, one);
    let address = "https://id.example/token/of/another";
    assert_eq!(through(another("exchange_url", address)).await, one);
    let page = "https://id.example/another/page";
    assert_eq!(through(another("sign_in_url", page)).await, None);

    let state = home.sent(&me, an_account_called(SECOND, "Second")).await;
    home.tells(tokens("tokens of the second", None, None));
    home.back(&me, &state).await.unwrap();
    let two = Some("2. Each has to be connected again.".to_owned());
    // Another call than before, whose card waits still.
    assert_eq!(through(another("id", "client-3")).await, two);
}

/// An account is kept with no more scopes than it could be asked for with, so
/// that it can be connected again whatever its provider says: more than that
/// is refused as it is connected and as it is renewed, and never read as if
/// nothing had been said.
#[tokio::test]
async fn an_account_has_no_more_scopes_than_a_card_names() {
    let many: Vec<_> = (0..65).map(|nth| format!("s{nth}")).collect();
    let many: Vec<_> = many.iter().map(String::as_str).collect();
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_client(1)).await;
    let state = home.sent(&me, an_account(ACCOUNT, 1)).await;
    home.tells(tokens("tokens 1", None, Some(&many)));
    let refused = home.back(&me, &state).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "scopes_not_kept");
    assert_eq!(home.known(&me, ACCOUNT).await.1, None);

    let state = home.sent(&me, an_account(ACCOUNT, 1)).await;
    let ends = home.now() + 30_000;
    home.tells(tokens("tokens 1", Some(ends), Some(&many[..64])));
    home.back(&me, &state).await.unwrap();
    assert_eq!(
        home.whole(&me, ACCOUNT).await["scopes"]
            .as_array()
            .unwrap()
            .len(),
        64
    );
    let leave = home.attaches(&me, 1).await;
    home.tells(tokens("tokens 2", None, Some(&many)));
    let renewed = home.sanctum.vault().renewed(leave, &Pins::default()).await;
    let refused = renewed.map(drop).unwrap_err();
    let said = (refused.class, refused.reason.as_str());
    assert_eq!(said, (Class::SetupRequired, "scopes_not_kept"));
    let account = home.whole(&me, ACCOUNT).await;
    assert_eq!(account["revision"], 1);
    // All of them go on the card that asks for them again, and for others.
    let mut again = an_account(ACCOUNT, 2);
    again["scopes"] = account["scopes"].clone();
    asked(home.authorize(&me, raw(again.clone())).await);
    let others: Vec<_> = (0..64).map(|nth| format!("another{nth}")).collect();
    again["scopes"] = json!(others);
    asked(home.authorize(&me, raw(again)).await);
}

/// Two lists of scopes that an account may each have fit on one card, however
/// their lengths fall: with a fact for each scope where that is few, and with
/// as many to a fact as it holds where it is not.
#[tokio::test]
async fn an_account_may_be_asked_for_with_any_other_scopes() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_client(1)).await;
    let service = |nth: usize| format!("https://www.googleapis.com/auth/service{nth:02}.readonly");
    // As few as can be to a fact: no third goes beside a long one and a short.
    let uneven = |from: usize| {
        let of = move |nth: usize| {
            [
                format!("{:0253}", from + nth),
                format!("s{:04}", from + nth),
            ]
        };
        (0..7).flat_map(of).collect::<Vec<_>>()
    };
    let mut lists: Vec<_> = [8, 11, 12, 14, 16, 17, 40]
        .into_iter()
        .map(|many| {
            let of = |from: usize| (from..from + many).map(service).collect::<Vec<_>>();
            (of(0), of(1))
        })
        .collect();
    lists.push((uneven(0), uneven(100)));
    for (nth, (had, asks)) in lists.into_iter().enumerate() {
        let entry = EntryId::mint(nth as u64 + 9, [nth as u8 + 9; 10]).to_string();
        let mut args = an_account_called(&entry, &format!("Mail {nth}"));
        args["scopes"] = json!(had);
        let state = home.sent(&me, args.clone()).await;
        home.tells(tokens("tokens 1", None, None));
        home.back(&me, &state).await.unwrap();
        args["revision"] = json!(2);
        args["scopes"] = json!(asks);
        let card = asked(home.authorize(&me, raw(args)).await);
        let facts = home.card(&me, card).await.facts;
        let said = |label: &str| {
            let of = facts.iter().filter(|fact| fact.label == label);
            let each = of.flat_map(|fact| fact.value.split(", ").map(str::to_owned));
            each.collect::<BTreeSet<_>>()
        };
        let all = |scopes: Vec<String>| scopes.into_iter().collect::<BTreeSet<_>>();
        assert_eq!(said("Access it asks for"), all(asks), "{nth}");
        assert_eq!(said("Until now: access granted"), all(had), "{nth}");
    }
}

/// Leave to use an account is of what it might do as leave was given. Renewed
/// by another request, or by the very one it was given for, as one that may do
/// something else, it goes out by no leave of before, and its new tokens are
/// kept for whoever is let use it next. Renewed as it was, nobody is asked.
#[tokio::test]
async fn leave_ends_as_an_account_is_renewed_to_do_something_else() {
    let home = home();
    let me = home.connected(Some(home.now() + 30_000)).await;
    let (vault, pins) = (home.sanctum.vault(), Pins::default());
    let [one, two, three] = [
        home.attaches(&me, 1).await,
        home.attaches(&me, 2).await,
        home.attaches(&me, 3).await,
    ];
    let ends = home.now() + 45_000;
    home.tells(tokens(
        "tokens 2",
        Some(ends),
        Some(&["mail.send", "mail.read"]),
    ));
    // What is always allowed stands for as long as leave does.
    let card = asked_card(home.checks(to_send(person_of(&me), 5)).await);
    answer(home.says(&me, card, "allow_always").await);
    let same = vault.renewed(one, &pins).await.unwrap();
    assert_eq!(home.sends(same).await.envelope.0, "tokens 2");
    assert_eq!(home.stands(&me).await.len(), 1);

    home.tells(tokens("tokens 3", None, Some(&["mail.read", "files.read"])));
    for allowed in [two, three] {
        let refused = vault.renewed(allowed, &pins).await.map(drop).unwrap_err();
        let said = (refused.class, refused.reason.as_str());
        assert_eq!(said, (Class::Stale, "revision_not_next"));
    }
    assert!(home.stands(&me).await.is_empty());
    // One of the two renewed it, and what came of that is what there is.
    let account = home.whole(&me, ACCOUNT).await;
    assert_eq!(account["scopes"], json!(["files.read", "mail.read"]));
    let anew = vault.renewed(home.attaches(&me, 4).await, &pins).await;
    assert_eq!(home.sends(anew.unwrap()).await.envelope.0, "tokens 3");
}

/// Between the renewal and the sending the service's own address is looked up, and
/// another call may renew the account meanwhile. What goes out is what it was renewed
/// to, if it may do what it might as leave was given, and nothing if it may not.
#[tokio::test]
async fn what_is_handed_over_is_the_account_as_leave_was_given_for_it() {
    for (scopes, goes) in [
        (["mail.read", "mail.send"], Ok("tokens 2")),
        (["mail.read", "files.read"], Err("revision_not_next")),
    ] {
        let home = home();
        let ends = home.now() + 2 * MINUTE_MS;
        let me = home.connected(Some(ends)).await;
        let (vault, pins) = (home.sanctum.vault(), Pins::default());
        let [one, other] = [home.attaches(&me, 1).await, home.attaches(&me, 2).await];
        // The first has its token, and goes to look its service up.
        let one = vault.renewed(one, &pins).await.unwrap();
        home.clock.advance_ms(MINUTE_MS);
        home.tells(tokens("tokens 2", None, Some(&scopes)));
        drop(vault.renewed(other, &pins).await);
        assert_eq!(home.whole(&me, ACCOUNT).await["revision"], 2);

        let (cards, store) = (home.sanctum.cards(), home.sanctum.store());
        let handed = store.write(Lane::Normal, move |tx| cards.stands(tx, one));
        let handed = match handed.await {
            Ok(allowed) => Ok(home.sends(allowed).await.envelope.0),
            Err(why) => Err(why.reason.as_str().to_owned()),
        };
        let goes = goes.map(ToOwned::to_owned).map_err(ToOwned::to_owned);
        assert_eq!(handed, goes);
    }
}

/// The client that an account was signed for through has to serve the home as
/// the account is written, and not only as its code was traded: one that ended
/// or changed meanwhile would never renew it.
#[tokio::test]
async fn an_account_is_connected_through_no_client_that_is_gone_by_then() {
    for is_there in [true, false] {
        let home = home();
        let me = home.alice().await;
        home.stores(&me, a_client(1)).await;
        if is_there {
            let state = home.sent(&me, an_account(ACCOUNT, 1)).await;
            home.tells(tokens("tokens 1", None, None));
            home.back(&me, &state).await.unwrap();
        }
        let revision = if is_there { 2 } else { 1 };
        let state = home.sent(&me, an_account(ACCOUNT, revision)).await;
        let sanctum = home.sanctum.clone();
        let ends = move |_: &Job| {
            let ended = std::thread::spawn(move || {
                let runtime = tokio::runtime::Builder::new_current_thread().build();
                let client = EntryId::parse(CLIENT).unwrap();
                runtime.unwrap().block_on(revokes(&sanctum, client));
            });
            ended.join().unwrap();
            tokens("tokens 2", None, None)
        };
        let _ = home.teller.clone().goes_by(ends, Vec::new());
        let refused = home.back(&me, &state).await.unwrap_err();
        home.teller.forgets();
        assert_eq!(refused.reason.as_str(), "oauth_client_changed");
        let known = home.known(&me, ACCOUNT).await.1;
        assert_eq!(known.map(|it| it.revision), is_there.then_some(1));
    }
}

/// An account that a restore holds back is put in use as it is connected
/// again, and its card says so.
#[tokio::test]
async fn an_account_held_back_is_said_to_be_put_in_use() {
    let home = home();
    let me = home.connected(None).await;
    let says = async || {
        let card = asked(home.authorize(&me, raw(an_account(ACCOUNT, 2))).await);
        let facts = home.card(&me, card).await.facts;
        facts.iter().any(|it| it.label == "Until now: state")
    };
    holds_back(&home.sanctum, EntryId::parse(ACCOUNT).unwrap()).await;
    assert!(says().await);
    let state = home.sent(&me, an_account(ACCOUNT, 2)).await;
    // Held back again, or given back, while its person is at the page.
    let item = ACCOUNT.to_owned();
    answer(door::gives_back(&home, &me, &alice(), item).await);
    let refused = home.back(&me, &state).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "revision_not_next");
    assert_eq!(home.whole(&me, ACCOUNT).await["revision"], 1);
}

/// What is signed is for the one client that was shown. Another that says the
/// same addresses and is another administrator's is not it, though it is the
/// one used first by then.
#[tokio::test]
async fn an_account_is_connected_through_no_other_client_of_the_same_addresses() {
    let home = home();
    let me = home.alice().await;
    let other = door::bob_administers(&home, &me).await;
    home.stores(&me, a_client(1)).await;
    let by = async || {
        let asks = home.authorize(&me, raw(an_account(ACCOUNT, 1))).await;
        let card = asked(asks);
        let shown = home.card(&me, card).await;
        let mut facts = shown.facts.into_iter();
        let by = facts.find(|it| it.label == "Who set these two addresses");
        (card, by.unwrap().value)
    };
    let (card, whose) = by().await;
    assert_eq!(whose, "You");
    answer(home.signs(&me, &alice(), card).await);

    let mut theirs = a_client(1);
    theirs["entry"] = json!(BOT);
    theirs["client"]["id"] = json!("another client");
    let stored = asked(home.put(&other, raw(theirs.clone())).await);
    answer(home.signs(&other, &bob(), stored).await);
    home.seals();
    answer(home.put(&other, with(stored, theirs)).await);
    let first = json!({ "entry": BOT, "default": true });
    answer(home.update(&other, first).await);

    let changed = home.authorize(&me, with(card, an_account(ACCOUNT, 1)));
    assert_ne!(asked(changed.await), card);
    assert_eq!(by().await.1, "An administrator of this CYFR");
    assert!(home.grants().is_empty());
}

/// A client that changed while a person was at the page opens no attempt
/// that was made as it was before: they are told, and nothing is asked.
#[tokio::test]
async fn an_attempt_is_of_the_client_it_was_begun_as() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_client(1)).await;
    let state = home.sent(&me, an_account(ACCOUNT, 1)).await;
    home.stores(&me, a_client(2)).await;
    let changed = home.back(&me, &state).await.unwrap_err();
    assert_eq!(changed.reason.as_str(), "oauth_client_changed");
    assert_eq!(home.grants().len(), 1);
}

/// However many need an account whose token is about to run out, the
/// provider is asked once, and all of them go on with what came of it.
#[tokio::test]
async fn an_account_is_renewed_once_however_many_ask() {
    let home = home();
    let ends = home.now() + 60 * MINUTE_MS;
    let me = home.connected(Some(ends)).await;
    let (vault, pins) = (home.sanctum.vault(), Pins::default());
    let [one, two, three] = [
        home.attaches(&me, 1).await,
        home.attaches(&me, 2).await,
        home.attaches(&me, 3).await,
    ];
    // Long before its end nothing is asked.
    home.clock.advance_ms(ends - home.now() - MINUTE_MS - 1);
    let kept = vault.renewed(one, &pins).await.unwrap();
    assert_eq!(home.sends(kept).await.envelope.0, "tokens 1");
    assert_eq!(home.grants().len(), 2);

    home.clock.advance_ms(1);
    // What it may do is what it was, however its provider says it.
    let same = ["mail.send", "mail.read", "mail.send"];
    home.tells(tokens("tokens 2", Some(ends * 2), Some(&same)));
    let (two, three) = tokio::join!(vault.renewed(two, &pins), vault.renewed(three, &pins));
    let renewed = Held {
        binding: Box::new(home.bound(2)),
        envelope: Envelope("tokens 2".to_owned()),
    };
    for allowed in [two, three] {
        assert_eq!(home.sends(allowed.unwrap()).await, renewed);
    }
    let grants = home.grants();
    let [_, _, (client, asked)] = &grants[..] else {
        panic!("{grants:?}")
    };
    assert_eq!(client.binding.entry.to_string(), CLIENT);
    let account = Held {
        binding: Box::new(home.bound(1)),
        envelope: Envelope("tokens 1".to_owned()),
    };
    let address = address();
    assert_eq!(*asked, Grant::Refresh { account, address });
    assert_eq!(pins.asked().len(), 1);
    // It is there for whoever attaches it next.
    assert_eq!(home.whole(&me, ACCOUNT).await["revision"], 2);
    assert_eq!(home.sends(home.attaches(&me, 4).await).await, renewed);
}

/// A provider that does not renew an account leaves it as it was, and so
/// does a teller that says nothing. That is asked again with the very same
/// envelope, since the teller remembers what it came to.
#[tokio::test]
async fn a_renewal_that_fails_changes_nothing_and_a_lost_one_is_asked_again() {
    let home = home();
    let ends = home.now() + 30_000;
    let me = home.connected(Some(ends)).await;
    let (vault, pins) = (home.sanctum.vault(), Pins::default());
    let before = home.whole(&me, ACCOUNT).await;
    home.tells(Answer::Refused {
        why: TellerRefusal::GrantRefused,
        sent: true,
    });
    let allowed = home.attaches(&me, 1).await;
    let refused = vault.renewed(allowed, &pins).await.map(drop).unwrap_err();
    assert_eq!(refused.reason.as_str(), "grant_refused");
    assert_eq!(home.whole(&me, ACCOUNT).await, before);

    let lost = || {
        let why = Refusal::new(Class::Uncertain, prima::Reason::new("lost"), "Lost.");
        let _ = home.teller.clone().answers(Err(why));
    };
    lost();
    lost();
    let allowed = home.attaches(&me, 2).await;
    let refused = vault.renewed(allowed, &pins).await.map(drop).unwrap_err();
    // Nobody can say whether the provider took the token it was asked with:
    // its person is told to connect the account again.
    let reconnect = (Class::SetupRequired, "grant_unfinished");
    assert_eq!((refused.class, refused.reason.as_str()), reconnect);
    assert_eq!(home.whole(&me, ACCOUNT).await, before);
    // And so where the provider answered and granted nothing, which the
    // teller says each time it is asked.
    for _ in 0..2 {
        home.tells(Answer::Refused {
            why: TellerRefusal::GrantFailed,
            sent: true,
        });
    }
    let allowed = home.attaches(&me, 9).await;
    let refused = vault.renewed(allowed, &pins).await.map(drop).unwrap_err();
    assert_eq!((refused.class, refused.reason.as_str()), reconnect);
    assert_eq!(home.whole(&me, ACCOUNT).await, before);
    lost();
    home.tells(tokens("tokens 2", None, None));
    let allowed = home.attaches(&me, 3).await;
    let allowed = vault.renewed(allowed, &pins).await.unwrap();
    assert_eq!(home.sends(allowed).await.envelope.0, "tokens 2");
    let refreshes: Vec<_> = home.grants().split_off(2);
    assert_eq!(refreshes.len(), 7);
    assert!(refreshes.iter().all(|it| *it == refreshes[0]));
}

/// No address is found while the network is away.
struct Away;

impl Addresses for Away {
    fn pin<'a>(&'a self, _host: &'a str, _port: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>> {
        const AWAY: Refusal = Refusal::new(
            Class::Unavailable,
            prima::Reason::new("provider_unreached"),
            "The account's provider couldn't be reached.",
        );
        Box::pin(async { Err(AWAY) })
    }
}

/// A token that still works serves a request that is over before it ends, where its
/// provider could not be asked for the next. It serves no other, none that nobody
/// knows the end of, and none once the provider may have been asked.
#[tokio::test]
async fn a_token_that_could_not_be_renewed_serves_what_ends_before_it_does() {
    let refused = |why, sent| vec![Ok(Answer::Refused { why, sent })];
    let lost = || {
        let why = prima::Reason::new("lost");
        Err(Refusal::new(Class::Uncertain, why, "Lost."))
    };
    let unmet = || refused(TellerRefusal::ConnectFailed, false);
    let spent = || refused(TellerRefusal::GrantFailed, true);
    let seconds = |most| Some(Duration::from_secs(most));
    for (answers, within, is_served) in [
        (Vec::new(), seconds(30), true),
        (unmet(), seconds(30), true),
        (Vec::new(), seconds(31), false),
        (unmet(), None, false),
        (
            refused(TellerRefusal::GrantRefused, true),
            seconds(1),
            false,
        ),
        ([spent(), spent()].concat(), seconds(1), false),
        ([vec![lost()], unmet()].concat(), seconds(1), false),
    ] {
        let case = format!("{answers:?} {within:?}");
        let home = home();
        let ends = home.now() + 30_000;
        let me = home.connected(Some(ends)).await;
        let (vault, pins) = (home.sanctum.vault(), Pins::default());
        let addresses: &dyn Addresses = if answers.is_empty() { &Away } else { &pins };
        for answer in answers {
            let _ = home.teller.clone().answers(answer);
        }
        let allowed = home.attaches(&me, 1).await;
        let served = vault.renewed_for(allowed, within, addresses).await;
        assert_eq!(served.is_ok(), is_served, "{case}");
        let Ok(served) = served else { continue };
        // It is good for as long as that token is.
        let lasts = |most| {
            served
                .lasts(most, home.clock.now())
                .map_err(|why| why.reason)
        };
        assert_eq!((lasts(20_000), lasts(40_000)), (Ok(20_000), Ok(30_000)));
        home.clock.advance_ms(30_000);
        assert_eq!(lasts(1), Err(prima::Reason::new("account_ran_out")));
        home.teller.forgets();
        assert_eq!(home.sends(served).await.envelope.0, "tokens 1");
    }
}

/// Nothing is kept of what a renewal came to. So a token goes out for as long as it
/// lasts, where the provider cannot be asked just then, also after it refused to renew
/// it or nobody knows what it said: what may be spent is what renews it.
#[tokio::test]
async fn a_token_goes_on_being_used_after_a_renewal_that_came_to_nothing() {
    let refused = |why, sent| Ok(Answer::Refused { why, sent });
    let lost = Err(Refusal::new(
        Class::Uncertain,
        prima::Reason::new("lost"),
        "Lost.",
    ));
    let unmet = refused(TellerRefusal::ConnectFailed, false);
    for answers in [
        vec![refused(TellerRefusal::GrantRefused, true)],
        vec![lost, unmet],
    ] {
        let case = format!("{answers:?}");
        let home = home();
        let me = home.connected(Some(home.now() + 30_000)).await;
        let (vault, pins) = (home.sanctum.vault(), Pins::default());
        for answer in answers {
            let _ = home.teller.clone().answers(answer);
        }
        let within = Some(Duration::from_secs(1));
        let first = home.attaches(&me, 1).await;
        let first = vault.renewed_for(first, within, &pins).await;
        assert!(first.is_err(), "{case}");
        let next = home.attaches(&me, 2).await;
        let next = vault.renewed_for(next, within, &Away).await.unwrap();
        home.teller.forgets();
        assert_eq!(home.sends(next).await.envelope.0, "tokens 1", "{case}");
    }
}

/// An account that ended while leave to use it was held is renewed for
/// nobody, and leave for anything else comes back as it was.
#[tokio::test]
async fn an_account_that_ended_is_not_renewed() {
    let home = home();
    let ends = home.now() + 30_000;
    let me = home.connected(Some(ends)).await;
    let (vault, pins) = (home.sanctum.vault(), Pins::default());
    let allowed = home.attaches(&me, 1).await;
    answer(home.revoke(&me, ACCOUNT).await);
    let refused = vault.renewed(allowed, &pins).await.map(drop).unwrap_err();
    assert_eq!(refused.reason.as_str(), "credential_not_found");
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    let allowed = home.attaches(&me, 2).await;
    let allowed = vault.renewed(allowed, &pins).await.unwrap();
    assert_eq!(home.sends(allowed).await.envelope.0, SEALED);
    assert_eq!(home.grants().len(), 2);
    assert!(pins.asked().is_empty());
}

/// An account whose client is gone is renewed by nobody, and says what is
/// missing.
#[tokio::test]
async fn an_account_whose_client_ended_says_so() {
    let home = home();
    let ends = home.now() + 30_000;
    let me = home.connected(Some(ends)).await;
    answer(home.revoke(&me, CLIENT).await);
    let allowed = home.attaches(&me, 1).await;
    let (vault, pins) = (home.sanctum.vault(), Pins::default());
    let refused = vault.renewed(allowed, &pins).await.map(drop).unwrap_err();
    assert_eq!(
        (refused.class, refused.reason.as_str()),
        (Class::SetupRequired, "oauth_client_required")
    );
    assert_eq!(home.grants().len(), 2);
}

impl Home {
    /// Bob, whom the home let in, with an account of the client Alice stored
    /// whose token ends at `expires_at`.
    async fn connects_bob(&self, expires_at: Option<u64>) -> Caller {
        let me = self.alice().await;
        self.stores(&me, a_client(1)).await;
        testing::let_in(&self.sanctum, &bob()).await;
        let him = self.signs_in(&bob()).await.unwrap().0;
        let state = self.bob_sent(&him, an_account(ACCOUNT, 1)).await;
        self.tells(tokens("tokens 1", expires_at, None));
        self.back(&him, &state).await.unwrap();
        him
    }

    /// The same as `sent`, of Bob.
    async fn bob_sent(&self, him: &Caller, args: Value) -> String {
        let begun = answer(self.asks_for(him, &bob(), args).await);
        said(begun["authorizing"]["url"].as_str().unwrap(), "state").to_owned()
    }
}

/// The client of an administrator whose account is closed serves nobody,
/// whether or not they are signed in anywhere, and serves them again once the
/// account is open.
#[tokio::test]
async fn a_closed_administrators_client_serves_nobody() {
    for is_signed_in in [true, false] {
        let home = home();
        let ends = home.now() + 30_000;
        let mut him = home.connects_bob(Some(ends)).await;
        if !is_signed_in {
            home.clock.advance_ms(14 * 24 * 60 * MINUTE_MS);
            him = home.signs_in(&bob()).await.unwrap().0;
        }
        let [one, two] = [home.attaches(&him, 1).await, home.attaches(&him, 2).await];

        home.directory.close(&alice().identifier);
        testing::follow_all(&home.sanctum).await;
        let (vault, pins) = (home.sanctum.vault(), Pins::default());
        let refused = vault.renewed(one, &pins).await.map(drop).unwrap_err();
        assert_eq!(refused.reason.as_str(), "oauth_client_required");
        // Nor is anyone asked to sign for an account through it.
        let asks = home.authorize(&him, raw(an_account(ACCOUNT, 2))).await;
        let nowhere = at(Class::SetupRequired, "oauth_client_required", Stage::Fresh);
        assert_eq!(why(asks), nowhere);
        assert_eq!(home.grants().len(), 2);

        home.directory
            .serve(&alice().identifier, alice().log.clone());
        testing::follow_all(&home.sanctum).await;
        home.tells(tokens("tokens 2", None, None));
        assert!(vault.renewed(two, &pins).await.is_ok());
    }
}

/// The provider's host is found only once the home heard that Alice's account
/// is closed.
struct Closes<'a>(&'a Home);

impl Addresses for Closes<'_> {
    fn pin<'a>(&'a self, _host: &'a str, _port: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>> {
        Box::pin(async {
            self.0.directory.close(&alice().identifier);
            testing::follow_all(&self.0.sanctum).await;
            Ok(address())
        })
    }
}

/// A renewal that began before its client's administrator was closed is not
/// asked for once they are.
#[tokio::test]
async fn an_account_is_not_renewed_as_a_client_that_closed_meanwhile() {
    let home = home();
    let him = home.connects_bob(Some(home.now() + 30_000)).await;
    let allowed = home.attaches(&him, 1).await;
    let renewed = home.sanctum.vault().renewed(allowed, &Closes(&home)).await;
    let refused = renewed.map(drop).unwrap_err();
    assert_eq!(refused.reason.as_str(), "oauth_client_required");
    assert_eq!(home.grants().len(), 2);
}

/// Whoever goes while they are at a provider's page brings nothing back once
/// they are here again. An account they had already is as it was.
#[tokio::test]
async fn a_grant_that_waits_is_over_once_its_person_was_gone() {
    for closes in [true, false] {
        let home = home();
        let him = home.connects_bob(None).await;
        let before = home.whole(&him, ACCOUNT).await;
        let mut beside = an_account(SECOND, 1);
        beside["name"] = json!("Beside");
        let waiting = [
            home.bob_sent(&him, an_account(ACCOUNT, 2)).await,
            home.bob_sent(&him, beside.clone()).await,
        ];

        let admin = home.alice().await;
        let back = goes_and_is_back(&home, &admin, &bob(), closes).await;
        for state in &waiting {
            assert_eq!(home.back(&back, state).await, Err(no_grant()), "{closes}");
        }
        assert_eq!(home.whole(&back, ACCOUNT).await, before);
        let state = home.bob_sent(&back, beside).await;
        home.tells(tokens("tokens 2", None, None));
        assert_eq!(home.back(&back, &state).await.unwrap().revision, 1);
    }
}

/// A gate of a test's has nobody at a provider's page, and one that refuses
/// refuses whoever comes back as it was told.
#[tokio::test]
async fn a_tests_gates_connect_nothing() {
    let came = || CameBack {
        state: "a state".to_owned(),
        code: GrantCode(CODE.to_owned()),
    };
    let caller = testing::person(testing::people().administrator);
    let allows = AllowGate::default().sanctum(Parts::default());
    let (vault, pins) = (allows.vault(), Pins::default());
    let connected = vault.connect(&caller, came(), &pins).await;
    assert_eq!(connected, Err(no_grant()));
    let told = Refusal::new(Class::Forbidden, prima::Reason::new("told_so"), "No.");
    let refuses = testing::RefuseGate(told.clone()).sanctum(Parts::default());
    let connected = refuses.vault().connect(&caller, came(), &pins).await;
    assert_eq!(connected, Err(told));
}

/// What was allowed for good with an account goes on however often the home
/// renews its tokens. Once its person authorized it again it is asked about
/// anew: they may have signed in as somebody else there.
#[tokio::test]
async fn what_was_allowed_with_an_account_ends_as_it_is_authorized_again() {
    let home = home();
    let ends = home.now() + 30_000;
    let me = home.connected(Some(ends)).await;
    let person = person_of(&me);
    let line = |number| to_send(person, number);
    let card = asked_card(home.checks(line(1)).await);
    answer(home.says(&me, card, "allow_always").await);
    let allowed = async |number| match home.checks(line(number)).await {
        Checked::Allowed(allowed) => Some(allowed),
        Checked::Asked(_) => None,
        Checked::Refused(why) => panic!("{why}"),
    };
    let (vault, pins) = (home.sanctum.vault(), Pins::default());
    let first = allowed(2).await.expect("it was allowed for good");
    home.tells(tokens("tokens 2", Some(ends + 60 * MINUTE_MS), None));
    let renewed = vault.renewed(first, &pins).await.unwrap();
    assert_eq!(home.sends(renewed).await.binding.revision, 2);
    assert!(allowed(3).await.is_some());

    // While they are at the page it is the account it was.
    let state = home.sent(&me, an_account(ACCOUNT, 3)).await;
    assert!(allowed(4).await.is_some());
    home.tells(tokens("tokens 3", None, None));
    let again = home.back(&me, &state).await.unwrap();
    assert_eq!((again.revision, again.entered), (3, 3));
    assert!(allowed(5).await.is_none());
    assert_eq!(answers_kept(&home.sanctum, person).await, 0);
}

/// Leave that was given for an account and not used yet is for that one,
/// however often the home renews it. Once its person authorized it again, as
/// somebody else it may be or for another place in a request, or narrowed it,
/// nothing is sent with it by leave of before, whether or not its token is
/// about to run out.
#[tokio::test]
async fn leave_of_before_attaches_no_account_that_is_another_since() {
    let home = home();
    let ends = home.now() + 30_000;
    let me = home.connected(Some(ends)).await;
    let (vault, pins) = (home.sanctum.vault(), Pins::default());
    let [one, two, three] = [
        home.attaches(&me, 1).await,
        home.attaches(&me, 2).await,
        home.attaches(&me, 3).await,
    ];
    home.tells(tokens("tokens 2", Some(ends + 60 * MINUTE_MS), None));
    let renewed = vault.renewed(one, &pins).await.unwrap();
    assert_eq!(home.sends(renewed).await.envelope.0, "tokens 2");
    // It was allowed as revision 1, and is the same account as revision 2.
    let still = vault.renewed(two, &pins).await.unwrap();
    assert_eq!(home.sends(still).await.envelope.0, "tokens 2");

    let refuses = async |allowed| {
        let grants = home.grants().len();
        let refused = vault.renewed(allowed, &pins).await.map(drop).unwrap_err();
        let why = (refused.class, refused.reason.as_str());
        assert_eq!(why, (Class::Stale, "revision_not_next"));
        assert_eq!(home.grants().len(), grants);
    };
    let state = home.sent(&me, an_account(ACCOUNT, 3)).await;
    home.tells(tokens("another's tokens", None, None));
    home.back(&me, &state).await.unwrap();
    refuses(three).await;
    let anew = vault.renewed(home.attaches(&me, 4).await, &pins).await;
    let anew = home.sends(anew.unwrap()).await;
    assert_eq!(anew.envelope.0, "another's tokens");

    let state = home.sent(&me, an_account(ACCOUNT, 4)).await;
    home.tells(tokens("tokens 4", Some(home.now() + 30_000), None));
    let before = home.attaches(&me, 5).await;
    home.back(&me, &state).await.unwrap();
    refuses(before).await;

    let before = home.attaches(&me, 6).await;
    let mut to = an_account(ACCOUNT, 1)["destination"].take();
    to["paths"] = json!(["/v1"]);
    home.seals();
    let narrower = json!({ "entry": ACCOUNT, "destination": to });
    answer(home.update(&me, narrower).await);
    refuses(before).await;

    // Nor once it was connected to go elsewhere in a request, and what reads
    // it where it went before is offered it no more.
    let before = home.attaches(&me, 7).await;
    let mut elsewhere = an_account(ACCOUNT, 6);
    elsewhere["placement"] = json!("x-mail: {}");
    let state = home.sent(&me, elsewhere).await;
    home.tells(tokens("tokens 6", None, None));
    home.back(&me, &state).await.unwrap();
    refuses(before).await;
    let asked = home.checks(to_send(person_of(&me), 8)).await;
    assert_eq!(refused(asked), "no_credential_fits");
}

/// An account may be written after it was looked at and before the provider is
/// asked to renew it, or asked again: whoever wrote it may have gone, with
/// what they wrote still on its way. What is asked for, and what goes with the
/// request, is then of the account that leave was given for, or of none.
#[tokio::test]
async fn an_account_is_renewed_as_the_one_that_leave_was_given_for() {
    // What goes with a request that was allowed before `writes`, which comes
    // before the provider is asked the first time or the second, and the
    // revision of each account the provider was asked to renew.
    let asked_for = async |first: bool, writes: Writes| {
        let home = home();
        let me = home.connected(Some(home.now() + 30_000)).await;
        let allowed = home.attaches(&me, 1).await;
        let vault = home.sanctum.vault();
        let came_to = if first {
            home.tells(tokens("renewed", None, None));
            let during = Meanwhile(&home.sanctum, writes);
            vault.renewed(allowed, &during).await
        } else {
            let sanctum = home.sanctum.clone();
            // The provider may have taken the token, and granted nothing.
            let lost = move |_: &Job| {
                let written = std::thread::spawn(move || {
                    let runtime = tokio::runtime::Builder::new_current_thread().build();
                    runtime.unwrap().block_on(writes.to(&sanctum));
                });
                written.join().unwrap();
                Answer::Refused {
                    why: TellerRefusal::GrantFailed,
                    sent: true,
                }
            };
            let _ = home.teller.clone().goes_by(lost, Vec::new());
            home.tells(tokens("renewed", None, None));
            vault.renewed(allowed, &Pins::default()).await
        };
        let asked = home.grants().into_iter();
        let renewals: Vec<_> = asked
            .filter_map(|(_, grant)| match grant {
                Grant::Refresh { account, .. } => Some(account.binding.revision),
                _ => None,
            })
            .collect();
        home.teller.forgets();
        let sent = match came_to {
            Ok(allowed) => Ok(home.sends(allowed).await),
            Err(why) => Err(why.reason.as_str().to_owned()),
        };
        let sent = sent.map(|it| (it.binding.revision, it.envelope.0));
        (sent, renewals)
    };
    let another = Err("revision_not_next".to_owned());
    let renewed = Ok((3, "renewed".to_owned()));
    let first = asked_for(true, Writes::Another).await;
    assert_eq!(first, (another.clone(), vec![]));
    let again = asked_for(false, Writes::Another).await;
    assert_eq!(again, (another, vec![1]));
    // One that the home renewed itself is the same account.
    let first = asked_for(true, Writes::Renewed).await;
    assert_eq!(first, (renewed.clone(), vec![2]));
    let again = asked_for(false, Writes::Renewed).await;
    assert_eq!(again, (renewed, vec![1, 2]));
}

/// What the home renews of an account is the one its person authorized.
/// Authorized again, or narrowed, it is another, and called something else it
/// is not.
#[tokio::test]
async fn an_account_says_when_its_person_last_authorized_it() {
    let home = home();
    let ends = home.now() + 30_000;
    let me = home.connected(Some(ends)).await;
    let (vault, pins) = (home.sanctum.vault(), Pins::default());
    let stands = async || {
        let known = home.known(&me, ACCOUNT).await.1.unwrap();
        (known.revision, known.entered, known.expires_at)
    };
    assert_eq!(stands().await, (1, 1, Some(ends)));
    let hour = ends + 60 * MINUTE_MS;
    home.tells(tokens("tokens 2", Some(hour), None));
    let renewed = vault.renewed(home.attaches(&me, 1).await, &pins).await;
    assert!(renewed.is_ok());
    assert_eq!(stands().await, (2, 1, Some(hour)));

    let state = home.sent(&me, an_account(ACCOUNT, 3)).await;
    home.tells(tokens("tokens 3", None, None));
    let connected = home.back(&me, &state).await.unwrap();
    assert_eq!((connected.revision, connected.entered), (3, 3));
    assert_eq!(stands().await, (3, 3, None));

    answer(
        home.update(&me, json!({ "entry": ACCOUNT, "name": "Work" }))
            .await,
    );
    assert_eq!(stands().await, (3, 3, None));
    let mut to = an_account(ACCOUNT, 1)["destination"].take();
    to["paths"] = json!(["/v1"]);
    home.seals();
    answer(
        home.update(&me, json!({ "entry": ACCOUNT, "destination": to }))
            .await,
    );
    assert_eq!(stands().await, (4, 4, None));

    // A key that is entered again is, too.
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 2)).await;
    let known = home.known(&me, KEY).await.1.unwrap();
    assert_eq!((known.revision, known.entered), (2, 2));
}

/// What a card says of paths, of the credential that is stored and of the one
/// whose place it takes.
fn paths_on(facts: Vec<system::Fact>) -> [Vec<String>; 2] {
    [
        "Paths, and everything below them",
        "Until now: paths, and everything below them",
    ]
    .map(|label| {
        let of = facts.iter().filter(|fact| fact.label == label);
        of.map(|fact| fact.value.clone()).collect()
    })
}

/// The paths of a credential are said as they are matched, however they were
/// spelled, and as every one where one of them lets every path through.
#[tokio::test]
async fn a_card_says_the_paths_of_a_credential_as_they_are_matched() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_client(1)).await;
    let every = ["Every path"].as_slice();
    for (nth, (paths, said)) in [
        (json!([]), every),
        (json!(["/"]), every),
        (json!(["/v1", "/"]), every),
        (json!(["/v1/"]), &["/v1"]),
        (json!(["/v1"]), &["/v1"]),
        (json!(["/v1/", "/v2"]), &["/v1, /v2"]),
    ]
    .into_iter()
    .enumerate()
    {
        let of = |more: u8| EntryId::mint(1, [nth as u8 * 2 + more; 10]).to_string();
        let mut key = a_key(&format!("Key {nth}"), "api_key", &of(100), 1);
        key["destination"]["paths"] = paths.clone();
        let card = asked(home.put(&me, raw(key.clone())).await);
        let [now, before] = paths_on(home.card(&me, card).await.facts);
        assert_eq!(
            (now.as_slice(), before.len()),
            (
                &said.iter().map(ToString::to_string).collect::<Vec<_>>()[..],
                0
            ),
            "{paths}"
        );
        answer(home.says(&me, card, "cancel").await);
        home.stores(&me, key.clone()).await;
        key["revision"] = json!(2);
        key["destination"]["paths"] = json!(["/other"]);
        let card = asked(home.put(&me, raw(key)).await);
        let [now, before] = paths_on(home.card(&me, card).await.facts);
        assert_eq!(
            (now, before),
            (
                vec!["/other".to_owned()],
                said.iter().map(ToString::to_string).collect()
            ),
            "{paths}"
        );
        answer(home.says(&me, card, "cancel").await);

        let mut account = an_account_called(&of(101), &format!("Mail {nth}"));
        account["destination"]["paths"] = paths.clone();
        let card = asked(home.authorize(&me, raw(account)).await);
        let [now, _] = paths_on(home.card(&me, card).await.facts);
        assert_eq!(now, said, "{paths}");
        answer(home.says(&me, card, "cancel").await);
    }
}

/// The last fact of a credential is the digest of what its secret is sealed
/// with, and of nothing else that its card says.
#[tokio::test]
async fn the_fingerprint_on_a_card_is_of_what_is_sealed_with_the_secret() {
    let home = home();
    let me = home.alice().await;
    let mut facts = Vec::new();
    for page in ["https://id.example/authorize", "https://id.example/other"] {
        let mut client = a_client(1);
        client["client"]["sign_in_url"] = json!(page);
        let card = asked(home.put(&me, raw(client)).await);
        let shown = home.card(&me, card).await.facts;
        let of = |label: &str| {
            let fact = shown.iter().find(|fact| fact.label == label);
            fact.unwrap().value.clone()
        };
        assert_eq!(of("Sign-in address"), page);
        facts.push(of("Fingerprint of what this credential is limited to"));
        answer(home.says(&me, card, "cancel").await);
    }
    assert_eq!(facts[0], facts[1]);
}
