// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The vault in a home: what is known of each credential, and never what it holds.

use prima::teller::CredentialKind;
use sanctum::VaultEntry;
use sanctum::ops::{VaultList, VaultRevoke};

use super::shares::lendable;
use super::*;

impl Home {
    async fn revoke(&self, caller: &Caller, entry: &str) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<VaultRevoke>(
            caller,
            raw(json!({ "entry": entry })),
            move |call| Box::pin(async move { VaultHandlers::revoke(&*first, call).await }),
            sanctum::unrepeatable,
        )
        .await
    }

    async fn vault_list(&self, caller: &Caller, args: Value) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<VaultList>(
            caller,
            raw(args),
            move |call| Box::pin(async move { VaultHandlers::list(&*first, call).await }),
            sanctum::unrepeatable,
        )
        .await
    }

    /// Has the rows keep `entry` in the vault of `owner`, as a key.
    async fn keeps_key(&self, owner: &Caller, entry: VaultEntry) {
        let owner = person_of(owner);
        testing::store(&self.sanctum, owner, CredentialKind::ApiKey, entry).await;
    }

    /// What the vault's facade says `caller` has, all of it and of one.
    async fn known(&self, caller: &Caller, entry: &str) -> (Vec<VaultEntry>, Option<VaultEntry>) {
        let entry = EntryId::parse(entry).unwrap();
        let gate = self.sanctum.gate();
        let call = gate.admit::<VaultList>(caller, raw(json!({}))).await;
        let (call, vault) = (call.unwrap(), self.sanctum.vault());
        let known = self.sanctum.store().read(move |tx| {
            let grant = call.enter(tx)?;
            Ok::<_, Refusal>((vault.entries(tx, &grant)?, vault.entry(tx, &grant, entry)?))
        });
        known.await.unwrap()
    }
}

/// A run's request to the address of `lendable`, with whatever fits it.
fn to_send(person: PersonId, number: u64) -> Line {
    Line {
        kind: LineKind::Credential {
            need: "OpenAI".to_owned(),
            destination: lendable("OpenAI", KEY, 1).destination,
            to: To {
                method: Method::Post,
                host: "api.example.com".to_owned(),
                path: "/v1/chat".to_owned(),
            },
        },
        ..http(RunId::mint(1, [1; 10]), person, number, "a reagent")
    }
}

/// A list says a credential's name, its hosts and how it stands; one entry
/// says all that is known of it. Neither says what it holds, sealed or not.
#[tokio::test]
async fn a_vault_says_what_is_known_of_each_and_never_what_it_holds() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    let suspended = VaultEntry {
        live: false,
        ..lendable("Work", BOT, 3)
    };
    home.keeps_key(&me, suspended.clone()).await;
    let known = |entry: &str, revision: u64, name: &str, state: &str| {
        json!({
            "entry": entry, "revision": revision, "name": name, "kind": "api_key",
            "disclosable": false, "default": false, "state": state,
        })
    };
    let with = |mut said: Value, member: &str, value: Value| {
        said[member] = value;
        said
    };
    let (key, work) = (
        known(KEY, 1, "OpenAI", "live"),
        known(BOT, 3, "Work", "suspended"),
    );
    let hosts = || json!(["api.example.com"]);
    let listed = answer(home.vault_list(&me, json!({})).await);
    let expected = json!({ "entries": {
        "entries": [
            with(key.clone(), "hosts", hosts()),
            with(work.clone(), "hosts", hosts()),
        ],
        "more": false,
    } });
    assert_eq!(listed, expected);
    let one = answer(home.vault_list(&me, json!({ "entry": KEY })).await);
    let destination = a_key("OpenAI", "api_key", KEY, 1)["destination"].take();
    let whole = with(key, "destination", destination);
    assert_eq!(one, json!({ "entry": { "entry": whole } }));
    for said in [listed.to_string(), one.to_string()] {
        for held in [SEALED, "ccccc", "eeeee"] {
            assert!(!said.contains(held), "{said}");
        }
    }
    // The next page is after the last of this one.
    let next = answer(home.vault_list(&me, json!({ "after": KEY })).await);
    let rest = json!({ "entries": [with(work, "hosts", hosts())], "more": false });
    assert_eq!(next, json!({ "entries": rest }));
    // The facade has both, and says which may be attached now.
    let (all, one) = home.known(&me, BOT).await;
    let live = all.iter().map(|it| (it.name.as_str(), it.live));
    assert_eq!(
        live.collect::<Vec<_>>(),
        [("OpenAI", true), ("Work", false)]
    );
    assert_eq!(one, Some(suspended));
}

/// Another person's vault is one nobody else learns of: what is in it is what
/// is not there.
#[tokio::test]
async fn nobody_learns_of_anothers_vault() {
    let home = home();
    let me = home.alice().await;
    testing::let_in(&home.sanctum, &bob()).await;
    let other = home.signs_in(&bob()).await.unwrap().0;
    home.keeps_key(&me, lendable("OpenAI", KEY, 1)).await;
    let nothing = json!({ "entries": { "entries": [], "more": false } });
    let listed = answer(home.vault_list(&other, json!({})).await);
    assert_eq!(listed, nothing);
    let refusal = |answered: Outcome| {
        let refused = answered.map(|it| it.to_string()).unwrap_err();
        refused.refusal().clone()
    };
    let missing = refusal(home.vault_list(&other, json!({ "entry": BOT })).await);
    assert_eq!(missing.class, Class::NotFound);
    let theirs = home.vault_list(&other, json!({ "entry": KEY })).await;
    assert_eq!(refusal(theirs), missing);
    for entry in [BOT, KEY] {
        assert_eq!(refusal(home.revoke(&other, entry).await), missing);
    }
    assert_eq!(home.known(&other, KEY).await, (Vec::new(), None));
    assert_eq!(home.known(&me, KEY).await.0.len(), 1);
}

/// A credential that ended is ended for good, with all that is shared of it:
/// it is said to be, is there to nobody who would use it, goes with no
/// request, and holds no secret again.
#[tokio::test]
async fn a_credential_that_ended_holds_nothing_again() {
    let home = home();
    let me = home.alice().await;
    let (owner, bob) = (person_of(&me), PersonId::mint(1, [2; 10]));
    testing::resident(&home.sanctum, bob).await;
    let key = lendable("OpenAI", KEY, 1);
    home.keeps_key(&me, key.clone()).await;
    assert_eq!(home.known(&me, KEY).await, (vec![key.clone()], Some(key)));
    let everyone = || json!({ "everyone": {} });
    let share = home.lends(owner, KEY, everyone()).await;
    let beside = home.lends(owner, TINCTURE, everyone()).await;
    assert!(home.enters(bob, share).await.is_ok());
    // Its person lets the reagent use it always.
    let card = asked_card(home.checks(to_send(owner, 1)).await);
    answer(home.says(&me, card, "allow_always").await);
    let sent = home.checks(to_send(owner, 2)).await;
    assert!(matches!(sent, Checked::Allowed(_)));

    let ended = json!({ "revoked": { "entry": KEY } });
    for _ in 0..2 {
        assert_eq!(answer(home.revoke(&me, KEY).await), ended);
    }
    assert_eq!(home.known(&me, KEY).await, (Vec::new(), None));
    let sent = home.checks(to_send(owner, 3)).await;
    assert_eq!(refused(sent), "no_credential_fits");
    let nothing = home.nothing(bob).await;
    assert_eq!(home.enters(bob, share).await, Err(nothing));
    assert!(home.enters(bob, beside).await.is_ok());
    let listed = answer(home.vault_list(&me, json!({ "entry": KEY })).await);
    assert_eq!(listed["entry"]["entry"]["state"], "revoked");

    let again = a_key("OpenAI", "api_key", KEY, 2);
    let card = asked(home.put(&me, raw(again.clone())).await);
    answer(home.signs(&me, &alice(), card).await);
    let stored = why(home.put(&me, with(card, again)).await);
    let refused = at(Class::Conflict, "credential_ended", Stage::Handler);
    assert_eq!(stored, refused);
    assert!(home.teller.asked().is_empty());
}

/// Ending a credential takes authority away, which a home without room still
/// does.
#[tokio::test]
async fn a_depleted_home_still_ends_a_credential() {
    let home = home();
    let me = home.alice().await;
    home.keeps_key(&me, lendable("OpenAI", KEY, 1)).await;
    home.depletes();
    answer(home.revoke(&me, KEY).await);
    assert_eq!(home.known(&me, KEY).await, (Vec::new(), None));
}

/// A client at a provider and a secret that signs are offered to no request,
/// wherever they are bound to.
#[tokio::test]
async fn what_attaches_to_no_request_is_offered_to_none() {
    let home = home();
    let owner = PersonId::mint(1, [1; 10]);
    testing::resident(&home.sanctum, owner).await;
    for (kind, entry) in [
        (CredentialKind::OauthClient, KEY),
        (CredentialKind::Signing, BOT),
    ] {
        let name = format!("{kind:?}");
        testing::store(&home.sanctum, owner, kind, lendable(&name, entry, 1)).await;
    }
    let sent = home.checks(to_send(owner, 1)).await;
    assert_eq!(refused(sent), "no_credential_fits");
}
