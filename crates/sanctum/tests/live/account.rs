// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An account of a home's own, from its person's signature to its renewal,
//! with the teller that is shipped: what the home's rows keep of each step
//! is what that teller opens the next one with.

use std::sync::Arc;

use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::{Actor, CardId, EntryRef, Ingress, Operation};
use sanctum::cards::{Allowed, Chain, Checked, Code, Line, LineKind, Link, To};
use sanctum::ops::system::Card;
use sanctum::ops::{
    SystemCards, SystemHandlers, SystemSettle, VaultAuthorize, VaultHandlers, VaultIntake, VaultPut,
};
use sanctum::testing::{Directory, LiveGate, Parts, alice, signs_in};
use sanctum::{Addresses, Admitted, Caller, CameBack, Outcome, RawCall, RawSubject, Sanctum};
use serde_json::{Value, json};

use super::*;

const ORIGIN: &str = "https://home.example";
const CLIENT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8701";
const ACCOUNT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8702";
const HOUR_MS: u64 = 3_600_000;

/// The provider's host is at this address.
struct At(SocketAddr);

impl Addresses for At {
    fn pin<'a>(&'a self, host: &'a str, port: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>> {
        assert_eq!((host, port), (UPSTREAM, self.0.port()));
        Box::pin(async { Ok(self.0) })
    }
}

fn raw(args: &Value, card: Option<CardId>) -> RawCall {
    RawCall {
        confirmation: card,
        ..RawCall::new(serde_json::value::to_raw_value(args).unwrap().into())
    }
}

fn answer(answered: Outcome) -> Value {
    let answered = answered.unwrap_or_else(|why| panic!("{why}"));
    serde_json::from_str(answered.get()).unwrap()
}

/// What answers one call.
type Answers<O> =
    fn(Arc<Sanctum>, Admitted<O>) -> BoxFuture<'static, Result<<O as Operation>::Answer, Refusal>>;

/// Alice, signed in to a home of her own whose teller is the real one.
struct Signed {
    sanctum: Arc<Sanctum>,
    me: Caller,
}

impl Signed {
    async fn calls<O: Operation>(&self, raw: RawCall, first: Answers<O>) -> Outcome {
        let sanctum = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<O>(
            &self.me,
            raw,
            |call| first(sanctum, call),
            sanctum::unrepeatable,
        )
        .await
    }

    /// The one card that waits for Alice.
    async fn card(&self) -> Card {
        let subject = RawSubject(serde_json::value::to_raw_value(&json!({})).unwrap().into());
        let grant = self.sanctum.gate().open::<SystemCards>(&self.me, subject);
        let cards = SystemHandlers::cards(&*self.sanctum, grant.await.unwrap(), None);
        cards.await.unwrap().next().await.unwrap().data
    }

    async fn settles(&self, card: &Card, verdict: &str, signed: Option<Value>) {
        let mut args = json!({
            "card": card.card, "revision": card.revision, "verdict": verdict,
        });
        if let Some(signed) = signed {
            args["signed"] = signed;
        }
        let settle = self.calls::<SystemSettle>(raw(&args, None), |home, call| {
            Box::pin(async move { SystemHandlers::settle(&*home, call).await })
        });
        answer(settle.await);
    }

    /// Makes one call twice: Alice signs for it in between.
    async fn signs_for<O: Operation>(&self, args: &Value, first: Answers<O>) -> Value {
        let asked = self.calls::<O>(raw(args, None), first).await.unwrap_err();
        let card = self.card().await;
        assert_eq!(asked.card(), Some(card.card));
        let signed = alice().passkey_signs(card.signing.as_deref().unwrap());
        self.settles(&card, "sign", Some(json!(signed))).await;
        answer(self.calls::<O>(raw(args, Some(card.card)), first).await)
    }

    /// Leave for one request with the account, which goes to `port`.
    async fn attaches(&self, number: u64, destination: &Destination) -> Allowed {
        let principal = self.me.person().unwrap();
        let id = RunId::mint(1, [1; 10]);
        let line = || Line {
            by: Actor::Run { id, principal },
            fence: Generation::FIRST,
            number,
            chain: Chain::of(
                Vec::new(),
                Link {
                    code: Code::whole(Digest::of(b"a reagent")),
                    entry: Some(EntryRef::parse("r:local.http:2.0.4").unwrap()),
                },
            ),
            digest: Digest::of(&number.to_be_bytes()),
            kind: LineKind::Credential {
                need: "Example".to_owned(),
                destination: destination.clone(),
                placement: Placement::declared("authorization: Bearer {}"),
                to: To {
                    method: Method::Post,
                    host: UPSTREAM.to_owned(),
                    path: "/v1/chat".to_owned(),
                },
            },
            facts: Vec::new(),
            until: None,
        };
        let checks = async || {
            let (cards, line) = (self.sanctum.cards(), line());
            let store = self.sanctum.store();
            let checked = store.write(arca::Lane::Normal, move |tx| cards.check(tx, line));
            checked.await.unwrap()
        };
        assert!(matches!(checks().await, Checked::Asked(_)));
        self.settles(&self.card().await, "allow_once", None).await;
        let Checked::Allowed(allowed) = checks().await else {
            panic!("it was allowed")
        };
        allowed
    }
}

/// The one run of this test is at work throughout.
struct AtWork;

impl sanctum::ExecutionFences for AtWork {
    fn holds(
        &self,
        _rows: &arca::AthanorRead<'_, '_>,
        _execution: sanctum::Execution,
    ) -> Result<bool, Refusal> {
        Ok(true)
    }
}

#[tokio::test]
async fn a_home_connects_an_account_attaches_it_and_renews_it() {
    let authority = Authority::new();
    let teller = Teller::start(&[&authority.root()]);
    let parts = Parts {
        custody: Custody::new(&teller.socket()),
        directory: Arc::new(Directory::holding(&[&alice()])),
        fences: Arc::new(AtWork),
        ..Parts::default()
    };
    // The teller says when a token ends by the time it is.
    let clock = parts.clock.clone();
    let sanctum = Arc::new(LiveGate.sanctum(parts));
    let epoch = std::time::SystemTime::UNIX_EPOCH.elapsed().unwrap();
    let real = u64::try_from(epoch.as_millis()).unwrap();
    clock.advance_ms(real - sanctum.store().now().0);
    let opened = opening(sanctum.store().generation());
    let hello = sanctum.custody().hello(sanctum.store().home(), opened);
    let intake = hello.await.unwrap().intake;

    let people = sanctum.people();
    let session = signs_in(&sanctum, &alice(), ORIGIN).await.unwrap();
    let me = people.session(&session.token, ORIGIN, Ingress::Loopback);
    let me = me.await.unwrap().into();
    let home = Signed { sanctum, me };

    // The provider and what its tokens are for, at one address over TLS.
    let (address, at) = free_address().await;
    let mut provider = authority.serves(at, 4);
    let served = tokio::task::spawn_blocking(move || {
        let says = [
            r#"{"access_token":"ya29.first","refresh_token":"1//r","expires_in":3600}"#,
            "you sent ya29.first.",
            r#"{"access_token":"ya29.second","expires_in":3600}"#,
            "you sent ya29.second.",
        ];
        says.map(|body| provider.answers(&answer_of(body)))
    });

    // The client, sealed as the kernel's form seals it.
    let answered = home.calls::<VaultIntake>(raw(&json!({}), None), |home, call| {
        Box::pin(async move { home.intake(call).await })
    });
    let answered = answer(answered.await);
    let exchange = format!("https://{UPSTREAM}:{}/token", address.port());
    let mut bound = binding(CredentialKind::OauthClient, address.port());
    bound.destination.scheme = Scheme::Https;
    bound.home = home.sanctum.store().home();
    bound.athanor = serde_json::from_value(answered["intake"]["athanor"].clone()).unwrap();
    bound.entry = EntryId::parse(CLIENT).unwrap();
    bound.placement = None;
    bound.oauth = Some(OauthBinding {
        token_endpoint: exchange.clone(),
        client_id: "client-1".to_owned(),
    });
    let sealed = seal_as_a_browser(&intake, &bound, r#"{"client_secret":"GOCSPX-1"}"#);
    let client = json!({
        "entry": CLIENT, "revision": 1, "name": "Example app", "kind": "oauth_client",
        "provider": "Example", "destination": bound.destination, "disclosable": false,
        "client": {
            "id": "client-1", "exchange_url": exchange,
            "sign_in_url": format!("https://{UPSTREAM}/authorize"),
        },
        "sealed": sealed,
    });
    home.signs_for::<VaultPut>(&client, |home, call| {
        Box::pin(async move { home.put(call).await })
    })
    .await;

    // Begun, and back with a code.
    let account = json!({
        "entry": ACCOUNT, "revision": 1, "name": "Mail", "provider": "Example",
        "destination": bound.destination, "placement": "authorization: Bearer {}",
        "scopes": ["mail.read"], "returns": "browser",
    });
    let begun = home.signs_for::<VaultAuthorize>(&account, |home, call| {
        Box::pin(async move { home.authorize(call).await })
    });
    let begun = begun.await;
    let url = begun["authorizing"]["url"].as_str().unwrap();
    let said = |name: &str| {
        let pairs = url.split(['?', '&']);
        let mut named = pairs.filter_map(|pair| pair.strip_prefix(name)?.strip_prefix('='));
        named.next().unwrap().to_owned()
    };
    let came = CameBack {
        state: said("state"),
        code: GrantCode("4/0A".to_owned()),
    };
    let (vault, at) = (home.sanctum.vault(), At(address));
    let connected = vault.connect(&home.me, came, &at).await.unwrap();
    assert_eq!((connected.revision, connected.live), (1, true));

    // Attached as it is, and once its hour is over as it was renewed.
    let sends = async |number| {
        let allowed = home.attaches(number, &bound.destination).await;
        let allowed = vault.renewed(allowed, &at).await.unwrap();
        let request = request("https", address.port(), address, "{}");
        let mut sent = sanctum::testing::custody::sends(home.sanctum.custody(), allowed, request)
            .await
            .unwrap();
        read(&mut sent.body).await
    };
    assert_eq!(sends(1).await, "you sent [REDACTED].");
    clock.advance_ms(HOUR_MS);
    assert_eq!(sends(2).await, "you sent [REDACTED].");

    let asked = served.await.unwrap();
    let [code, first, refresh, second] = &asked[..] else {
        panic!("{asked:?}")
    };
    for part in ["code=4%2F0A", "client_secret=GOCSPX-1", "code_verifier="] {
        assert!(code.contains(part), "{code}");
    }
    // The page was asked with the challenge of the verifier the code is
    // traded with.
    let (_, verifier) = code.split_once("code_verifier=").unwrap();
    let verifier = verifier.split('&').next().unwrap();
    let challenge = Digest::of(verifier.as_bytes());
    assert_eq!(
        said("code_challenge"),
        b64::encode_url(challenge.as_bytes())
    );
    assert!(first.contains("authorization: Bearer ya29.first\r\n"));
    assert!(refresh.contains("refresh_token=1%2F%2Fr"), "{refresh}");
    assert!(second.contains("authorization: Bearer ya29.second\r\n"));
}

fn answer_of(body: &str) -> String {
    super::answer("200 OK", body)
}
