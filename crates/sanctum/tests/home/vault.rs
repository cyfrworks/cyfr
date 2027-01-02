// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The vault in a home: what is known of each credential, and never what it holds.

use prima::teller::{CredentialKind, TellerRefusal};
use sanctum::ops::{VaultList, VaultRevoke, VaultUpdate, system};
use sanctum::testing::{holds_back, renames, sealed, shown_to};
use sanctum::{MacScheme, PresentedMac, Raw, Reader, VaultEntry};

use super::shares::lendable;
use super::*;

mod grants;

impl Home {
    pub(super) async fn update(&self, caller: &Caller, args: Value) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<VaultUpdate>(
            caller,
            raw(args),
            move |call| Box::pin(async move { VaultHandlers::update(&*first, call).await }),
            sanctum::unrepeatable,
        )
        .await
    }

    /// Everything a list says of `entry`, one of `caller`'s own.
    async fn whole(&self, caller: &Caller, entry: &str) -> Value {
        let listed = self.vault_list(caller, json!({ "entry": entry })).await;
        answer(listed)["entry"]["entry"].take()
    }

    pub(super) async fn revoke(&self, caller: &Caller, entry: &str) -> Outcome {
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

    pub(super) async fn vault_list(&self, caller: &Caller, args: Value) -> Outcome {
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
pub(super) fn to_send(person: PersonId, number: u64) -> Line {
    Line {
        kind: LineKind::Credential {
            need: "OpenAI".to_owned(),
            destination: lendable("OpenAI", KEY, 1).destination,
            placement: Placement::declared("authorization: Bearer {}"),
            to: To {
                method: Method::Post,
                host: "api.example.com".to_owned(),
                path: "/v1/chat".to_owned(),
            },
        },
        ..http(RunId::mint(1, [1; 10]), person, number, "a reagent")
    }
}

/// A list says a credential's name, its hosts, where in a request it goes and
/// how it stands; one entry says all that is known of it. Neither says what it holds, sealed or not.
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
    let goes = |said: Value| {
        let said = with(said, "hosts", json!(["api.example.com"]));
        with(said, "placement", json!("authorization: Bearer {}"))
    };
    let listed = answer(home.vault_list(&me, json!({})).await);
    // It names no path yet: it can be shared once it does.
    let lent = with(goes(key.clone()), "shareable", json!("narrowed"));
    let expected = json!({ "entries": {
        "entries": [lent, goes(work.clone())],
        "more": false,
    } });
    assert_eq!(listed, expected);
    let one = answer(home.vault_list(&me, json!({ "entry": KEY })).await);
    let mut stored = a_key("OpenAI", "api_key", KEY, 1);
    let whole = with(key, "destination", stored["destination"].take());
    let whole = with(whole, "placement", stored["placement"].take());
    assert_eq!(one, json!({ "entry": { "entry": whole } }));
    for said in [listed.to_string(), one.to_string()] {
        for held in [SEALED, "ccccc", "eeeee"] {
            assert!(!said.contains(held), "{said}");
        }
    }
    // The next page is after the last of this one.
    let next = answer(home.vault_list(&me, json!({ "after": KEY })).await);
    let rest = json!({ "entries": [goes(work)], "more": false });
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

/// The card of a new credential shows where in a request it goes, as it is
/// sealed and as it is kept, and nothing its form said another way is taken.
#[tokio::test]
async fn a_credential_is_signed_for_with_where_it_goes_in_a_request() {
    let home = home();
    let me = home.alice().await;
    let mut key = a_key("OpenAI", "api_key", KEY, 1);
    key["placement"] = json!("x-api-key: {}");
    let card = asked(home.put(&me, raw(key.clone())).await);
    let shown = home.card(&me, card).await;
    let sent_as = shown
        .facts
        .iter()
        .find(|fact| fact.label == "Sent as, with {} for the credential");
    let sent_as = sent_as.map(|fact| fact.value.as_str());
    assert_eq!(sent_as, Some("x-api-key: {}"));
    answer(home.signs(&me, &alice(), card).await);
    home.seals();
    answer(home.put(&me, with(card, key.clone())).await);
    let asked_of_it = home.teller.asked();
    let Some((Job::Seal { binding, .. }, _)) = asked_of_it.last() else {
        panic!("a secret is sealed")
    };
    let bound = binding.placement.as_ref().map(Placement::as_str);
    assert_eq!(bound, Some("x-api-key: {}"));
    assert_eq!(home.whole(&me, KEY).await["placement"], "x-api-key: {}");

    // Every call says it in the one spelling, or is none.
    for spelled in ["X-API-Key: {}", "x-api-key: ", "content-length: {}", "{}"] {
        let mut other = a_key("Other", "api_key", BOT, 1);
        other["placement"] = json!(spelled);
        let refused = why(home.put(&me, raw(other)).await);
        assert_eq!(refused.0, Class::InvalidArgument, "{spelled}");
    }
}

/// What CYFR sends says where in a request it goes, a key that code may see
/// too, and a kind that goes in none says nothing. Whatever says otherwise is
/// refused before its person signs for it.
#[tokio::test]
async fn a_credential_says_where_it_goes_unless_it_goes_nowhere() {
    let home = home();
    let me = home.alice().await;
    let header = Some("authorization: Bearer {}");
    let (path, query) = (Some("/bot{}"), Some("?key={}"));
    let socket = Some("socket /d/token + authorization: Bot {}");
    let wrongly = Some("placement_refused");
    let unsaid = Some("placement_unsaid");
    for (kind, placement, refused) in [
        ("api_key", header, None),
        ("api_key", query, None),
        ("api_key", path, wrongly),
        ("api_key", socket, wrongly),
        ("api_key", None, unsaid),
        ("registry", header, None),
        ("registry", path, wrongly),
        ("registry", None, unsaid),
        ("chat", path, None),
        ("chat", socket, None),
        ("chat", None, unsaid),
        ("bundle", None, None),
        ("bundle", header, wrongly),
        ("signing", None, None),
        ("signing", header, wrongly),
    ] {
        let mut credential = a_key("It", kind, KEY, 1);
        let members = credential.as_object_mut().unwrap();
        members.remove("placement");
        members.extend(placement.map(|it| ("placement".to_owned(), json!(it))));
        if matches!(kind, "bundle" | "signing") {
            members.remove("destination");
        }
        let seen: &[bool] = match kind {
            "api_key" => &[false, true],
            "bundle" => &[true],
            _ => &[false],
        };
        for disclosable in seen {
            credential["disclosable"] = json!(disclosable);
            let on = format!("{kind} {placement:?} {disclosable}");
            let put = home.put(&me, raw(credential.clone())).await;
            match refused {
                Some(reason) => {
                    let expected = at(Class::InvalidArgument, reason, Stage::Fresh);
                    assert_eq!(why(put), expected, "{on}");
                }
                None => drop(asked(put)),
            }
        }
    }
    assert!(home.teller.asked().is_empty());
}

/// What a run may have a credential for is where that is bound to go in a
/// request. A manifest that names another place, where the service would show
/// it, finds none that fits and raises no card.
#[tokio::test]
async fn a_credential_fits_only_what_has_it_where_it_is_bound_to_go() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    let line = |number, placement| {
        let line = to_send(person_of(&me), number);
        let LineKind::Credential {
            need,
            destination,
            to,
            ..
        } = line.kind
        else {
            panic!("a request with a credential")
        };
        let placement = Placement::declared(placement);
        let kind = LineKind::Credential {
            need,
            destination,
            placement,
            to,
        };
        Line { kind, ..line }
    };
    for (number, elsewhere) in [(1, "x-note: {}"), (2, "?user={}"), (3, "authorization: {}")] {
        let Checked::Refused(refused) = home.checks(line(number, elsewhere)).await else {
            panic!("{elsewhere} is allowed or asked about")
        };
        assert_eq!(refused.reason.as_str(), "no_credential_fits");
        assert!(refused.message.contains(elsewhere), "{}", refused.message);
    }
    assert!(home.waiting(&me).await.is_empty());
    let card = asked_card(home.checks(line(4, "authorization: Bearer {}")).await);
    answer(home.says(&me, card, "allow_always").await);
    // What is always allowed is still for the one place.
    let there = home.checks(line(5, "authorization: Bearer {}")).await;
    assert!(matches!(there, Checked::Allowed(_)));
    let Checked::Refused(why) = home.checks(line(6, "x-note: {}")).await else {
        panic!("it is sent where the service would show it")
    };
    assert_eq!(why.reason.as_str(), "no_credential_fits");
    // Its person is told what is needed, and where they add it.
    for said in ["sent as x-note: {}", "under Settings → Credentials"] {
        assert!(why.message.contains(said), "{}", why.message);
    }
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
        let refused = answered.map(drop).unwrap_err();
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
    let share = home.lends_key(owner, KEY, everyone()).await;
    let third = PersonId::mint(1, [3; 10]);
    testing::resident(&home.sanctum, third).await;
    let beside = home.lends(third, json!({ "person": bob })).await;
    assert!(home.offered(bob, share).await.is_some());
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
    assert_eq!(home.offered(bob, share).await, None);
    assert_eq!(home.offered(bob, beside).await, Some(third));
    let listed = answer(home.vault_list(&me, json!({ "entry": KEY })).await);
    assert_eq!(listed["entry"]["entry"]["state"], "revoked");

    let stored = why(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 2))).await);
    let refused = at(Class::Conflict, "credential_ended", Stage::Fresh);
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

/// `destination` with `paths` in the place of its own.
fn to_paths(paths: &[&str]) -> Value {
    let mut destination = a_key("It", "api_key", KEY, 1)["destination"].take();
    destination["paths"] = json!(paths);
    destination
}

/// Of what a card says, each fact of what stands there now, by its label.
pub(super) fn of_before(facts: Vec<system::Fact>) -> Vec<(String, String)> {
    let is_of = |fact: &system::Fact| {
        let labels = ["Replaces", "Default", "Your shares of it"];
        labels.contains(&fact.label.as_str()) || fact.label.starts_with("Until now")
    };
    let of = facts.into_iter().filter(is_of);
    of.map(|fact| (fact.label, fact.value)).collect()
}

/// A name and a default are changed with nobody asked to sign, and one
/// credential of a provider is its default at most.
#[tokio::test]
async fn a_credential_is_renamed_and_made_the_default_of_its_provider() {
    let home = home();
    let me = home.alice().await;
    let third = "ent_01a09fee-045b-770b-b745-a62792bb8797";
    for (name, entry, provider) in [
        ("One", KEY, "OpenAI"),
        ("Two", BOT, "openai"),
        ("Three", third, "Other"),
    ] {
        let mut args = a_key(name, "api_key", entry, 1);
        args["provider"] = json!(provider);
        home.stores(&me, args).await;
    }
    let before = home.whole(&me, KEY).await;
    let updated = |entry: &str| json!({ "updated": { "entry": entry, "revision": 1 } });
    let renamed = json!({ "entry": KEY, "name": "Work" });
    assert_eq!(answer(home.update(&me, renamed).await), updated(KEY));
    let mut expected = before;
    expected["name"] = json!("Work");
    assert_eq!(home.whole(&me, KEY).await, expected);
    // Another's name is taken, and its own is not.
    let taken = at(Class::Conflict, "entry_taken", Stage::Handler);
    let two = home.update(&me, json!({ "entry": KEY, "name": "Two" }));
    assert_eq!(why(two.await), taken);
    let two = home.update(&me, json!({ "entry": KEY, "name": "tWO" }));
    assert_eq!(why(two.await), taken);
    // It may be spelled another way itself.
    let own = home.update(&me, json!({ "entry": KEY, "name": "WORK" }));
    assert_eq!(answer(own.await), updated(KEY));
    let own = home.update(&me, json!({ "entry": KEY, "name": "Work" }));
    assert_eq!(answer(own.await), updated(KEY));

    let defaults = async || {
        let mut defaults = Vec::new();
        for entry in [KEY, BOT, third] {
            defaults.push(home.whole(&me, entry).await["default"] == true);
        }
        defaults
    };
    for (entry, preferred, after) in [
        (third, true, [false, false, true]),
        (KEY, true, [true, false, true]),
        (BOT, true, [false, true, true]),
        (BOT, false, [false, false, true]),
    ] {
        let change = json!({ "entry": entry, "default": preferred });
        assert_eq!(answer(home.update(&me, change).await), updated(entry));
        assert_eq!(defaults().await, after);
    }
    // Nothing of it was the teller's to do, but what was stored.
    assert_eq!(home.teller.asked().len(), 3);
}

/// Credentials that name no provider are beside those for the same host and the
/// same use alone: making one the default takes it from nothing else.
#[tokio::test]
async fn a_default_is_taken_from_no_other_services_credential() {
    let home = home();
    let me = home.alice().await;
    let entries = [1, 2, 3, 4, 5].map(|n| format!("ent_01a09fee-045b-770b-b745-a62792bb880{n}"));
    let [one, two, other, bot, named] = &entries;
    let to = |name: &str, kind: &str, entry: &str, revision: u64, host: &str| {
        let mut args = a_key(name, kind, entry, revision);
        args["destination"]["hosts"] = json!([host]);
        args
    };
    home.stores(&me, to("One", "api_key", one, 1, "api.one.example"))
        .await;
    home.stores(&me, to("Two", "api_key", two, 1, "*.one.example"))
        .await;
    home.stores(&me, to("Other", "api_key", other, 1, "api.other.example"))
        .await;
    home.stores(&me, to("Bot", "chat", bot, 1, "api.one.example"))
        .await;
    let mut its = to("Named", "api_key", named, 1, "api.one.example");
    its["provider"] = json!("one.example");
    home.stores(&me, its).await;

    let defaults = async || {
        let mut first = Vec::new();
        for entry in &entries {
            if home.whole(&me, entry).await["default"] == true {
                first.push(entry.as_str());
            }
        }
        first
    };
    for entry in [other, bot, named, one] {
        answer(
            home.update(&me, json!({ "entry": entry, "default": true }))
                .await,
        );
    }
    assert_eq!(
        defaults().await,
        [one.as_str(), other.as_str(), bot.as_str(), named.as_str()]
    );
    answer(
        home.update(&me, json!({ "entry": two, "default": true }))
            .await,
    );
    assert_eq!(
        defaults().await,
        [two.as_str(), other.as_str(), bot.as_str(), named.as_str()]
    );
    // One that is replaced to go elsewhere too is first where it was, unless
    // another is first there.
    home.stores(&me, to("Two", "api_key", two, 2, "*.one.example"))
        .await;
    assert!(defaults().await.contains(&two.as_str()));
    let mut both = to("Two", "api_key", two, 3, "*.one.example");
    both["destination"]["hosts"] = json!(["*.one.example", "api.other.example"]);
    home.stores(&me, both).await;
    assert_eq!(
        defaults().await,
        [other.as_str(), bot.as_str(), named.as_str()]
    );
}

/// Each kind is stored as what the home does with it and as nothing else: a
/// bundle is for code to see, a key may be, and neither a bundle nor a secret
/// that signs is sent anywhere. Whatever says otherwise is refused before
/// anyone is asked to sign for it.
#[tokio::test]
async fn each_kind_is_stored_as_what_it_is_for() {
    let home = home();
    let me = home.alice().await;
    let refused = |reason| at(Class::InvalidArgument, reason, Stage::Fresh);
    // Whether it is sent somewhere, and whether code may see it.
    for (kind, is_sent, shown) in [
        ("api_key", true, &[false, true][..]),
        ("bundle", false, &[true]),
        ("registry", true, &[false]),
        ("chat", true, &[false]),
        ("signing", false, &[false]),
    ] {
        for (disclosable, sent) in [(false, true), (false, false), (true, true), (true, false)] {
            let mut args = a_key("It", kind, KEY, 1);
            args["disclosable"] = json!(disclosable);
            if !sent {
                args.as_object_mut().unwrap().remove("destination");
            }
            let on = format!("{kind} {disclosable} {sent}");
            let came = home.put(&me, raw(args)).await;
            if !shown.contains(&disclosable) {
                assert_eq!(why(came), refused("disclosure_unfit"), "{on}");
            } else if sent != is_sent {
                assert_eq!(why(came), refused("destination_unfit"), "{on}");
            } else {
                asked(came);
            }
        }
    }
    let mut args = a_key("Pair", "bundle", KEY, 1);
    args["disclosable"] = json!(true);
    args.as_object_mut().unwrap().remove("destination");
    home.stores(&me, args).await;
    let sealed = home.teller.asked();
    let Some((Job::Seal { binding, .. }, _)) = sealed.last() else {
        panic!("it was sealed")
    };
    assert_eq!(binding.destination, prima::dest::Destination::nowhere());
    assert_eq!(home.whole(&me, KEY).await.get("destination"), None);
    let listed = answer(home.vault_list(&me, json!({})).await);
    assert_eq!(listed["entries"]["entries"][0]["hosts"], json!([]));
    // Nor is it given an address after.
    let to = json!({ "entry": KEY, "destination": to_paths(&["/v1"]) });
    let widened = at(Class::Forbidden, "binding_widened", Stage::Handler);
    assert_eq!(why(home.update(&me, to).await), widened);
}

/// Who can read a credential is on the card that is signed for it, and true of
/// it: code that sees one can send it past the addresses it is bound to.
#[tokio::test]
async fn a_card_says_who_can_read_what_is_stored() {
    let home = home();
    let me = home.alice().await;
    let says = async |kind: &str, disclosable: bool, is_sent: bool| {
        let mut args = a_key(kind, kind, KEY, 1);
        args["disclosable"] = json!(disclosable);
        if !is_sent {
            args.as_object_mut().unwrap().remove("destination");
        }
        let card = home.card(&me, asked(home.put(&me, raw(args)).await)).await;
        let of = |label: &str| {
            let mut facts = card.facts.iter();
            facts
                .find(|it| it.label == label)
                .map(|it| it.value.clone())
        };
        (of("Who can read it").unwrap(), of("Who uses it"))
    };
    assert_eq!(says("api_key", false, true).await.0, read_by_nobody());
    assert_eq!(says("chat", false, true).await, (read_by_nobody(), None));
    let seen = says("api_key", true, true).await.0;
    assert!(
        seen.contains("can send it anywhere they can connect to"),
        "{seen}"
    );
    let bundle = says("bundle", true, false).await.0;
    assert!(bundle.contains("CYFR itself sends it nowhere"), "{bundle}");
    let signs = says("signing", false, false).await.0;
    assert!(signs.contains("checks signatures"), "{signs}");
}

/// The card of somebody's first key says each thing once: where it goes, what it
/// is and who can read it. How it goes there, and the digest of all of it, stand
/// last, where nobody has to judge them, and a port that is not the usual one does
/// not.
#[tokio::test]
async fn the_card_of_a_new_key_says_each_thing_once() {
    let home = home();
    let me = home.alice().await;
    let says = async |args: Value| {
        let card = home.card(&me, asked(home.put(&me, raw(args)).await)).await;
        let of = |aside: bool| -> Vec<(String, String)> {
            let facts = card.facts.iter().filter(|it| it.aside.is_some() == aside);
            facts
                .map(|it| (it.label.clone(), it.value.clone()))
                .collect()
        };
        (of(false), of(true))
    };
    let (mut seen, asides) = says(a_key("OpenAI", "api_key", KEY, 1)).await;
    let who = ("Who can read it".to_owned(), read_by_nobody());
    assert_eq!(seen.pop(), Some(who));
    let labels: Vec<_> = seen.iter().map(|it| &*it.0).collect();
    let whither = [
        "CYFR sends it only to",
        "Request methods",
        "Paths, and everything below them",
    ];
    assert_eq!(labels, [&whither[..], &["Kind", "Name"]].concat());
    let labels: Vec<_> = asides.iter().map(|it| &*it.0).collect();
    let how = ["Port", "Protocol", "Sent as, with {} for the credential"];
    let bound = "Fingerprint of what this credential is limited to";
    assert_eq!(labels, [&how[..], &[bound]].concat());

    let mut elsewhere = a_key("OpenAI", "api_key", KEY, 1);
    elsewhere["destination"]["port"] = json!(8443);
    let (seen, _) = says(elsewhere).await;
    assert!(
        seen.contains(&("Port".to_owned(), "8443".to_owned())),
        "{seen:?}"
    );
    // A port that is not the usual one brings its protocol with it. In an address a
    // credential is read by more than who it is sent to.
    let protocol = ("Protocol".to_owned(), "https".to_owned());
    assert!(seen.contains(&protocol), "{seen:?}");
    let mut in_address = a_key("OpenAI", "api_key", KEY, 1);
    in_address["placement"] = json!("?key={}");
    let (seen, _) = says(in_address).await;
    let sent = "Sent as, with {} for the credential";
    let sent = (sent.to_owned(), "?key={}".to_owned());
    assert!(seen.contains(&sent), "{seen:?}");
    // What is sent in another way than until now says both.
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    let mut again = a_key("OpenAI", "api_key", KEY, 2);
    again["placement"] = json!("x-api-key: {}");
    let (seen, _) = says(again).await;
    let of = |label: &str| seen.iter().find(|it| it.0 == label).map(|it| &*it.1);
    let now = "Sent as, with {} for the credential";
    assert_eq!(of(now), Some("x-api-key: {}"));
    let before = "Until now: sent as, with {} for the credential";
    assert_eq!(of(before), Some("authorization: Bearer {}"));
}

fn read_by_nobody() -> String {
    "Nobody. CYFR sends it to the addresses here and nowhere else.".to_owned()
}

/// What the card of `put` says of what stands there now: each of its facts that
/// is of that, by its label.
async fn says_of_before(home: &Home, me: &Caller, put: Value) -> Vec<(String, String)> {
    let card = home.card(me, asked(home.put(me, raw(put)).await)).await;
    of_before(card.facts)
}

/// Whoever replaces a credential is shown what stands there now and what will,
/// whatever kinds the two are: that it is no longer used, each thing that
/// will be otherwise, and that it is used first no more. What stays as it is
/// is not said twice, and a new one takes nothing's place.
#[tokio::test]
async fn a_replacement_shows_what_stands_there_now() {
    let home = home();
    let me = home.alice().await;
    let mut key = a_key("OpenAI", "api_key", KEY, 1);
    key["provider"] = json!("openai.example");
    assert_eq!(says_of_before(&home, &me, key.clone()).await, []);
    home.stores(&me, key.clone()).await;
    let first = json!({ "entry": KEY, "default": true });
    answer(home.update(&me, first).await);

    let of = |facts: &[(&str, &str)]| {
        let facts = facts.iter();
        let owned = |(label, value): &(&str, &str)| ((*label).to_owned(), (*value).to_owned());
        facts.map(owned).collect::<Vec<_>>()
    };
    let gone = (
        "Replaces",
        "“OpenAI”. CYFR no longer uses the old one once this is done.",
    );
    key["revision"] = json!(2);
    assert_eq!(says_of_before(&home, &me, key.clone()).await, of(&[gone]));
    // What code read of one is where it was read.
    let mut read = a_key("Read", "api_key", BOT, 1);
    read["disclosable"] = json!(true);
    home.stores(&me, read.clone()).await;
    read["revision"] = json!(2);
    let was_read = (
        "Replaces",
        "“Read”. CYFR no longer uses the old one once this is done. Reagents and programs that \
         read it may still have it. Revoke it where you got it, too.",
    );
    assert_eq!(says_of_before(&home, &me, read).await, of(&[was_read]));

    key["name"] = json!("Other");
    key["disclosable"] = json!(true);
    key["destination"]["hosts"] = json!(["api.example.com", "b.example"]);
    key["destination"]["paths"] = json!(["/v1"]);
    key["placement"] = json!("x-api-key: {}");
    let wider = of(&[
        gone,
        ("Until now: CYFR sent it only to", "api.example.com"),
        ("Until now: paths, and everything below them", "Every path"),
        (
            "Until now: sent as, with {} for the credential",
            "authorization: Bearer {}",
        ),
        ("Until now: reagents and programs could read it", "No"),
        // What it was first among goes elsewhere in a request than it will.
        (
            "Default",
            "It is the default now, and no longer is once this is done.",
        ),
    ]);
    assert_eq!(says_of_before(&home, &me, key.clone()).await, wider);

    let mut signs = a_key("Hook", "signing", KEY, 2);
    signs.as_object_mut().unwrap().remove("destination");
    let another = of(&[
        gone,
        ("Until now: kind", "API key"),
        ("Until now: provider", "openai.example"),
        ("Until now: CYFR sent it only to", "api.example.com"),
        ("Until now: protocol and port", "https, 443"),
        ("Until now: request methods", "POST"),
        ("Until now: paths, and everything below them", "Every path"),
        (
            "Until now: sent as, with {} for the credential",
            "authorization: Bearer {}",
        ),
        (
            "Default",
            "It is the default now, and no longer is once this is done.",
        ),
    ]);
    assert_eq!(says_of_before(&home, &me, signs).await, another);
}

/// A credential that a restore holds back is put in use by a replacement, and
/// its card says so. One that was held back since, or was given back since, is
/// signed for anew.
#[tokio::test]
async fn a_replacement_says_that_it_puts_what_is_held_back_in_use() {
    let held_back = (
        "Until now: state".to_owned(),
        "Suspended since the restore. This puts it back in use.".to_owned(),
    );
    for is_held_back in [true, false] {
        let home = home();
        let me = home.alice().await;
        let entry = EntryId::parse(KEY).unwrap();
        home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
        let put = |revision: u64| a_key("OpenAI", "api_key", KEY, revision);
        if is_held_back {
            holds_back(&home.sanctum, entry).await;
        }
        let said = says_of_before(&home, &me, put(2)).await;
        assert_eq!(said.contains(&held_back), is_held_back);
        let card = asked(home.put(&me, raw(put(2))).await);
        answer(home.signs(&me, &alice(), card).await);
        if is_held_back {
            // It is what was signed for, and in use from here on.
            home.seals();
            answer(home.put(&me, with(card, put(2))).await);
            assert_eq!(home.whole(&me, KEY).await["state"], "live");
        } else {
            holds_back(&home.sanctum, entry).await;
            let again = asked(home.put(&me, with(card, put(2))).await);
            assert_ne!(again, card);
            assert!(
                says_of_before(&home, &me, put(2))
                    .await
                    .contains(&held_back)
            );
            assert_eq!(home.whole(&me, KEY).await["state"], "suspended");
        }
    }
    // Given back while its card said that it was held back.
    let home = home();
    let me = home.alice().await;
    let entry = EntryId::parse(KEY).unwrap();
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    holds_back(&home.sanctum, entry).await;
    let put = a_key("OpenAI", "api_key", KEY, 2);
    let card = asked(home.put(&me, raw(put.clone())).await);
    answer(home.signs(&me, &alice(), card).await);
    answer(door::gives_back(&home, &me, &alice(), KEY.to_owned()).await);
    let again = asked(home.put(&me, with(card, put.clone())).await);
    assert_ne!(again, card);
    assert!(!says_of_before(&home, &me, put).await.contains(&held_back));
}

/// What there was is told from what there was not by itself, and not by how a
/// card writes it: a provider may be called what is said where there is none.
#[tokio::test]
async fn a_replacement_tells_a_name_from_none() {
    let home = home();
    let me = home.alice().await;
    let mut key = a_key("OpenAI", "api_key", KEY, 1);
    key["provider"] = json!("None");
    home.stores(&me, key).await;
    let said = says_of_before(&home, &me, a_key("OpenAI", "api_key", KEY, 2)).await;
    let provider = said
        .iter()
        .find(|(label, _)| label == "Until now: provider");
    assert_eq!(provider.unwrap().1, "None");
}

/// A bundle is for code to see. Kept from code it would be of use to nothing,
/// so that is refused, as it is where one is entered, and the teller is asked
/// nothing.
#[tokio::test]
async fn a_bundle_is_not_kept_from_code() {
    let home = home();
    let me = home.alice().await;
    let mut bundle = a_key("Pair", "bundle", KEY, 1);
    bundle.as_object_mut().unwrap().remove("destination");
    let unfit = at(Class::InvalidArgument, "disclosure_unfit", Stage::Fresh);
    assert_eq!(why(home.put(&me, raw(bundle.clone())).await), unfit);
    bundle["disclosable"] = json!(true);
    home.stores(&me, bundle).await;
    let (before, sealed) = (home.whole(&me, KEY).await, home.teller.asked().len());
    let change = json!({ "entry": KEY, "disclosable": false });
    let unfit = at(Class::InvalidArgument, "disclosure_unfit", Stage::Handler);
    assert_eq!(why(home.update(&me, change).await), unfit);
    assert_eq!(home.whole(&me, KEY).await, before);
    assert_eq!(home.teller.asked().len(), sealed);
}

/// What is stored takes the place of what its person was shown it does. One
/// that is called otherwise since, or that is used first since, stands as it
/// was until they sign for that: a card that waits is withdrawn for another,
/// and one that was signed lets nothing on.
#[tokio::test]
async fn a_replacement_is_of_what_its_person_was_shown() {
    let named = json!({ "entry": KEY, "name": "Work" });
    // Written as it was by whatever shows it.
    let unseen = json!({ "entry": KEY, "name": "Open\u{200b}AI" });
    let first = json!({ "entry": KEY, "default": true });
    for change in [named, unseen, first] {
        let home = home();
        let me = home.alice().await;
        home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
        let mut other = a_key("Hook", "signing", KEY, 2);
        other.as_object_mut().unwrap().remove("destination");
        let waits = asked(home.put(&me, raw(other.clone())).await);
        answer(home.update(&me, change).await);
        let card = asked(home.put(&me, raw(other.clone())).await);
        assert_ne!(card, waits);
        let state = testing::card_state(&home.sanctum, waits).await;
        assert_eq!(state, "withdrawn");
        assert_eq!(asked(home.put(&me, raw(other.clone())).await), card);

        answer(home.signs(&me, &alice(), card).await);
        let back = json!({ "entry": KEY, "name": "Before" });
        answer(home.update(&me, back).await);
        let before = home.whole(&me, KEY).await;
        let again = asked(home.put(&me, with(card, other.clone())).await);
        assert_ne!(again, card);
        assert_eq!(home.whole(&me, KEY).await, before);
        answer(home.signs(&me, &alice(), again).await);
        home.seals();
        answer(home.put(&me, with(again, other)).await);
    }
}

/// The commit is held to the same: what becomes another thing while the teller
/// seals what takes its place stays, and nothing is stored.
#[tokio::test]
async fn a_replacement_is_of_what_stands_there_as_it_is_written() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    let put = a_key("OpenAI", "api_key", KEY, 2);
    let card = asked(home.put(&me, raw(put.clone())).await);
    answer(home.signs(&me, &alice(), card).await);
    let sanctum = home.sanctum.clone();
    let seals = move |_: &Job| {
        let renamed = std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().build();
            let entry = EntryId::parse(KEY).unwrap();
            runtime.unwrap().block_on(renames(&sanctum, entry, "Work"));
        });
        renamed.join().unwrap();
        Answer::Sealed {
            envelope: Envelope(SEALED.to_owned()),
        }
    };
    let _ = home.teller.clone().goes_by(seals, Vec::new());
    let outdated = at(Class::Conflict, "confirmation_outdated", Stage::Handler);
    assert_eq!(why(home.put(&me, with(card, put)).await), outdated);
    let stands = home.whole(&me, KEY).await;
    assert_eq!(
        (&stands["name"], &stands["revision"]),
        (&json!("Work"), &json!(1))
    );
}

/// A credential that is stored again and may then do more than others were
/// given is theirs no more, however it is stored afterwards, and its card says
/// so. One bound to the same or to less still is.
#[tokio::test]
async fn a_credential_stored_again_is_lent_for_no_more_than_it_was() {
    let bearer = "authorization: Bearer {}";
    let put = |revision: u64, kind: &str, paths: &[&str], placement: &str, disclosable: bool| {
        let mut args = a_key("OpenAI", kind, KEY, revision);
        args["destination"]["paths"] = json!(paths);
        args["disclosable"] = json!(disclosable);
        if matches!(kind, "bundle" | "signing") {
            args.as_object_mut().unwrap().remove("destination");
        } else {
            args["placement"] = json!(placement);
        }
        args
    };
    for (kind, paths, placement, disclosable, lent) in [
        ("api_key", &["/v1"][..], bearer, false, true),
        ("api_key", &["/v1/chat"], bearer, false, true),
        ("bundle", &["/v1"], bearer, true, false),
        ("api_key", &["/v1", "/v2"], bearer, false, false),
        ("api_key", &[], bearer, false, false),
        ("api_key", &["/v1"], "x-api-key: {}", false, false),
        ("api_key", &["/v1"], bearer, true, false),
        ("signing", &["/v1"], bearer, false, false),
    ] {
        let home = home();
        let me = home.alice().await;
        let (owner, bob) = (person_of(&me), PersonId::mint(1, [2; 10]));
        testing::resident(&home.sanctum, bob).await;
        let on = format!("{kind} {paths:?} {placement} {disclosable}");
        home.stores(&me, put(1, "api_key", &["/v1"], bearer, false))
            .await;
        let share = home.lends_key(owner, KEY, json!({ "everyone": {} })).await;
        let next = put(2, kind, paths, placement, disclosable);
        let said = says_of_before(&home, &me, next.clone()).await;
        let then = match lent {
            true => "They stay. The people you share it with can use the new one too.",
            false => "All of them end once this is done.",
        };
        let mut shares = said
            .iter()
            .filter(|(label, _)| label == "Your shares of it");
        assert_eq!(shares.next().map(|it| &*it.1), Some(then), "{on}");
        home.stores(&me, next).await;
        assert_eq!(home.offered(bob, share).await.is_some(), lent, "{on}");
        home.stores(&me, put(3, "api_key", &["/v1"], bearer, false))
            .await;
        let still = home.offered(bob, share).await.is_some();
        assert_eq!(still, lent && paths == ["/v1"], "{on}");
    }
}

/// Whoever is asked to sign can have what they sign for: a name that is taken
/// and a credential that changed are told before.
#[tokio::test]
async fn nobody_signs_for_what_the_vault_refuses_as_it_stands() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    let taken = at(Class::Conflict, "entry_taken", Stage::Fresh);
    // A manifest that names a credential means either of these.
    for name in ["OpenAI", "openai"] {
        let again = home.put(&me, raw(a_key(name, "api_key", BOT, 1)));
        assert_eq!(why(again.await), taken, "{name}");
    }
    let stale = at(Class::Stale, "revision_not_next", Stage::Fresh);
    let old = home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1)));
    assert_eq!(why(old.await), stale);
    // What came to be so once it was signed is told in the commit.
    let args = a_key("Work", "api_key", BOT, 1);
    let card = asked(home.put(&me, raw(args.clone())).await);
    answer(home.signs(&me, &alice(), card).await);
    let named = json!({ "entry": KEY, "name": "Work" });
    answer(home.update(&me, named).await);
    let taken = at(Class::Conflict, "entry_taken", Stage::Handler);
    assert_eq!(why(home.put(&me, with(card, args)).await), taken);
}

/// A credential made the default takes that from what it can stand in for
/// alone: a bundle, which goes with no request, takes it from no key, and one
/// that is narrowed in the same call is compared as it is narrowed.
#[tokio::test]
async fn a_default_is_compared_as_what_it_will_be() {
    let home = home();
    let me = home.alice().await;
    let hosts = |hosts: &[&str]| {
        let mut to = to_paths(&[]);
        to["hosts"] = json!(hosts);
        to
    };
    let first = async |entry: &str| home.whole(&me, entry).await["default"] == true;
    let third = "ent_01a09fee-045b-770b-b745-a62792bb8797";
    let mut one = a_key("One", "api_key", KEY, 1);
    one["destination"] = hosts(&["other.example"]);
    let mut both = a_key("Both", "api_key", BOT, 1);
    both["destination"] = hosts(&["one.example", "other.example"]);
    for args in [one, both] {
        home.stores(&me, args).await;
    }
    answer(
        home.update(&me, json!({ "entry": KEY, "default": true }))
            .await,
    );
    home.seals();
    let narrower = json!({
        "entry": BOT, "default": true, "destination": hosts(&["one.example"]),
    });
    answer(home.update(&me, narrower).await);
    assert!(first(KEY).await && first(BOT).await);
    // Nor from one that goes elsewhere in a request to the same service.
    let fourth = "ent_01a09fee-045b-770b-b745-a62792bb8796";
    let mut placed = a_key("Placed", "api_key", fourth, 1);
    placed["destination"] = hosts(&["other.example"]);
    placed["placement"] = json!("x-api-key: {}");
    home.stores(&me, placed).await;
    let change = json!({ "entry": fourth, "default": true });
    answer(home.update(&me, change).await);
    assert!(first(KEY).await && first(fourth).await);
    // Nor from one that no request could go with instead: by its method, or by
    // where it is narrowed to.
    for (revision, method, paths) in [(2, "GET", json!([])), (3, "POST", json!(["/v1", "/v2"]))] {
        let mut args = a_key("One", "api_key", KEY, revision);
        args["destination"]["methods"] = json!([method]);
        args["destination"]["paths"] = paths;
        home.stores(&me, args).await;
        let mut args = a_key("Both", "api_key", BOT, 2 * revision - 1);
        args["destination"]["paths"] = json!(["/v1", "/v3"]);
        home.stores(&me, args).await;
        let change = json!({ "entry": KEY, "default": true });
        answer(home.update(&me, change).await);
        let mut to = to_paths(&["/v3"]);
        to["methods"] = json!(["POST"]);
        home.seals();
        let change = json!({ "entry": BOT, "default": true, "destination": to });
        answer(home.update(&me, change).await);
        assert!(first(KEY).await && first(BOT).await, "{method}");
    }

    let named = |mut args: Value| {
        args["provider"] = json!("one.example");
        args
    };
    home.stores(&me, named(a_key("One", "api_key", KEY, 4)))
        .await;
    let mut bundle = named(a_key("Pair", "bundle", third, 1));
    bundle["disclosable"] = json!(true);
    bundle.as_object_mut().unwrap().remove("destination");
    home.stores(&me, bundle).await;
    for entry in [KEY, third] {
        answer(
            home.update(&me, json!({ "entry": entry, "default": true }))
                .await,
        );
    }
    assert!(first(KEY).await, "no request is given a bundle");
    // Of a key that code may see too, either could be shown.
    let mut seen = named(a_key("One", "api_key", KEY, 5));
    seen["disclosable"] = json!(true);
    home.stores(&me, seen).await;
    answer(
        home.update(&me, json!({ "entry": KEY, "default": true }))
            .await,
    );
    assert!(first(KEY).await && !first(third).await);
}

/// Naming no path and naming `/` are one: neither is a change of the other,
/// and the secret is not sealed again for it.
#[tokio::test]
async fn every_path_spelled_another_way_changes_nothing() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    let before = home.whole(&me, KEY).await;
    let asked = home.teller.asked().len();
    for paths in [&["/"][..], &[]] {
        let same = json!({ "entry": KEY, "destination": to_paths(paths) });
        let unchanged = json!({ "updated": { "entry": KEY, "revision": 1 } });
        assert_eq!(answer(home.update(&me, same).await), unchanged);
    }
    assert_eq!(home.whole(&me, KEY).await, before);
    assert_eq!(home.teller.asked().len(), asked);
    // Nor does a card say that it was otherwise.
    let mut again = a_key("OpenAI", "api_key", KEY, 2);
    again["destination"] = to_paths(&["/"]);
    let said = says_of_before(&home, &me, again).await;
    let labels: Vec<_> = said.iter().map(|(label, _)| label.as_str()).collect();
    assert_eq!(labels, ["Replaces"]);
}

/// Narrowing has the teller seal the same secret for less, as the next
/// revision. Anywhere else than it may be sent now is refused before the
/// teller is asked, and leaves it as it was.
#[tokio::test]
async fn a_destination_is_narrowed_and_never_widened() {
    let home = home();
    let me = home.alice().await;
    let mut key = a_key("OpenAI", "api_key", KEY, 1);
    key["destination"] = to_paths(&["/v1"]);
    home.stores(&me, key).await;
    let before = home.whole(&me, KEY).await;
    let stored = home.teller.asked().len();
    let with = |member: &str, value: Value| {
        let mut to = to_paths(&["/v1"]);
        to[member] = value;
        to
    };
    let wider = at(Class::Forbidden, "binding_widened", Stage::Handler);
    for to in [
        to_paths(&[]),
        to_paths(&["/v1", "/v2"]),
        with("hosts", json!(["api.example.com", "evil.example.com"])),
        with("hosts", json!(["*.example.com"])),
        with("methods", json!(["POST", "GET"])),
        with("port", json!(8443)),
        with("scheme", json!("http")),
    ] {
        let change = json!({ "entry": KEY, "name": "Other", "destination": to });
        assert_eq!(why(home.update(&me, change).await), wider, "{to}");
    }
    // What it is bound to already changes nothing.
    let same = home.update(
        &me,
        json!({ "entry": KEY, "destination": to_paths(&["/v1"]) }),
    );
    let unchanged = json!({ "updated": { "entry": KEY, "revision": 1 } });
    assert_eq!(answer(same.await), unchanged);
    // A teller that refuses leaves it as it was.
    let refused = Answer::Refused {
        why: TellerRefusal::Busy,
        sent: false,
    };
    let _ = home.teller.clone().answers(Ok(refused));
    let narrower = || json!({ "entry": KEY, "destination": to_paths(&["/v1/chat"]) });
    let busy = at(Class::RateLimited, "teller_busy", Stage::Handler);
    assert_eq!(why(home.update(&me, narrower()).await), busy);
    assert_eq!(home.whole(&me, KEY).await, before);
    assert_eq!(home.teller.asked().len(), stored + 1);

    let resealed = Answer::Sealed {
        envelope: Envelope("narrower".to_owned()),
    };
    let _ = home.teller.clone().answers(Ok(resealed));
    let next = json!({ "updated": { "entry": KEY, "revision": 2 } });
    assert_eq!(answer(home.update(&me, narrower()).await), next);
    let mut expected = before;
    expected["revision"] = json!(2);
    expected["destination"] = to_paths(&["/v1/chat"]);
    assert_eq!(home.whole(&me, KEY).await, expected);
    let asked = home.teller.asked();
    let Some((
        Job::Rewrap {
            binding,
            envelope,
            narrower,
            ..
        },
        _,
    )) = asked.last()
    else {
        panic!("it was sealed again")
    };
    assert_eq!(envelope.0, SEALED);
    let mut bound = binding.clone();
    bound.revision = 2;
    bound.destination = serde_json::from_value(to_paths(&["/v1/chat"])).unwrap();
    assert_eq!(*narrower, bound);
}

/// Nobody changes a credential that is not theirs or has ended, and is told
/// nothing of it.
#[tokio::test]
async fn a_credential_that_is_not_there_is_not_changed() {
    let home = home();
    let me = home.alice().await;
    testing::let_in(&home.sanctum, &bob()).await;
    let other = home.signs_in(&bob()).await.unwrap().0;
    home.keeps_key(&me, lendable("OpenAI", KEY, 1)).await;
    let nothing = at(Class::NotFound, "credential_not_found", Stage::Handler);
    let changes = |entry: &str| {
        [
            json!({ "entry": entry, "name": "Mine" }),
            json!({ "entry": entry, "default": true }),
            json!({ "entry": entry, "destination": to_paths(&["/v1/chat"]) }),
            json!({ "entry": entry, "destination": to_paths(&[]) }),
        ]
    };
    for change in changes(KEY).into_iter().chain(changes(BOT)) {
        assert_eq!(why(home.update(&other, change).await), nothing);
    }
    answer(home.revoke(&me, KEY).await);
    for change in changes(KEY) {
        assert_eq!(why(home.update(&me, change).await), nothing);
    }
    assert!(home.teller.asked().is_empty());
}

/// What is shared of a credential goes on at the narrower destination, and
/// what its person let code do with it is asked again.
#[tokio::test]
async fn narrowing_keeps_a_share_and_asks_again() {
    let home = home();
    let me = home.alice().await;
    let (owner, bob) = (person_of(&me), PersonId::mint(1, [2; 10]));
    testing::resident(&home.sanctum, bob).await;
    home.keeps_key(&me, lendable("OpenAI", KEY, 1)).await;
    let share = home.lends_key(owner, KEY, json!({ "everyone": {} })).await;
    let card = asked_card(home.checks(to_send(owner, 1)).await);
    answer(home.says(&me, card, "allow_always").await);
    let sent = home.checks(to_send(owner, 2)).await;
    assert!(matches!(sent, Checked::Allowed(_)));

    home.seals();
    let change = json!({ "entry": KEY, "destination": to_paths(&["/v1/chat"]) });
    answer(home.update(&me, change).await);
    assert!(home.offered(bob, share).await.is_some());
    asked_card(home.checks(to_send(owner, 3)).await);
    // And what goes past it now fits nothing.
    home.seals();
    let change = json!({ "entry": KEY, "destination": to_paths(&["/v1/chat/x"]) });
    answer(home.update(&me, change).await);
    let sent = home.checks(to_send(owner, 4)).await;
    assert_eq!(refused(sent), "no_credential_fits");
}

/// A secret that code may see is seen by none from the moment its person says
/// so: it is sealed again for what it was, less that, on a home without room
/// too. Letting code see one is entering it again.
#[tokio::test]
async fn code_is_kept_from_a_secret_in_place_and_let_see_none() {
    let home = home();
    let me = home.alice().await;
    let mut key = a_key("OpenAI", "api_key", KEY, 1);
    key["disclosable"] = json!(true);
    home.stores(&me, key).await;
    let before = home.whole(&me, KEY).await;
    let to = |disclosable: bool| json!({ "entry": KEY, "disclosable": disclosable });
    let updated = |revision: u64| json!({ "updated": { "entry": KEY, "revision": revision } });
    // What it is already changes nothing.
    assert_eq!(answer(home.update(&me, to(true)).await), updated(1));
    home.depletes();
    let no_room = at(Class::Unavailable, "storage_depleted", Stage::Room);
    let mut named = to(false);
    named["name"] = json!("Work");
    for gives in [named, to(true)] {
        assert_eq!(why(home.update(&me, gives).await), no_room);
    }
    home.seals();
    assert_eq!(answer(home.update(&me, to(false)).await), updated(2));
    let mut expected = before;
    (expected["revision"], expected["disclosable"]) = (json!(2), json!(false));
    assert_eq!(home.whole(&me, KEY).await, expected);
    let asked = home.teller.asked();
    let Some((
        Job::Rewrap {
            binding, narrower, ..
        },
        _,
    )) = asked.last()
    else {
        panic!("it was sealed again")
    };
    let mut bound = binding.clone();
    (bound.revision, bound.disclosable) = (2, false);
    assert_eq!(*narrower, bound);

    home.has_room(true);
    let widened = at(Class::Forbidden, "binding_widened", Stage::Handler);
    let mut wider = to(true);
    wider["destination"] = to_paths(&["/v1"]);
    for change in [to(true), wider] {
        assert_eq!(why(home.update(&me, change).await), widened);
    }
    assert_eq!(home.whole(&me, KEY).await, expected);
}

/// A home without room narrows where a credential may be sent, which only
/// takes away, and ends one. It gives none a new name and offers none
/// first, whatever the same call narrows.
#[tokio::test]
async fn a_depleted_home_narrows_a_credential_and_ends_one_and_changes_nothing_else() {
    let home = home();
    let me = home.alice().await;
    home.keeps_key(&me, lendable("OpenAI", KEY, 1)).await;
    let asked = home.teller.asked().len();
    home.depletes();
    let to = || to_paths(&["/v1/chat"]);
    let no_room = at(Class::Unavailable, "storage_depleted", Stage::Room);
    // Nor does it take a call that names where it may be sent and narrows
    // nothing: as wide as it was, wider, another's, and nothing at all.
    let wider = json!({ "entry": KEY, "destination": to_paths(&["/v1", "/v2"]) });
    for change in [
        json!({ "entry": KEY, "name": "Work", "destination": to() }),
        json!({ "entry": KEY, "default": true, "destination": to() }),
        json!({ "entry": KEY, "name": "Work" }),
        json!({ "entry": KEY, "default": true }),
        json!({ "entry": KEY, "destination": to_paths(&["/v1"]) }),
        json!({ "entry": KEY, "destination": to_paths(&[]) }),
        json!({ "entry": BOT, "destination": to() }),
        json!({ "entry": KEY }),
        wider.clone(),
    ] {
        assert_eq!(why(home.update(&me, change).await), no_room);
    }
    let known = home.known(&me, KEY).await.1.unwrap();
    assert_eq!((known.revision, known.name.as_str()), (1, "OpenAI"));
    // One that would widen it holds no key for having been refused there:
    // made again where there is room, it is refused for what it asks.
    let since = testing::decided(&home.sanctum).await.len();
    let widens = async || {
        let first = home.sanctum.clone();
        let gate = home.sanctum.gate();
        gate.answer::<VaultUpdate>(
            &me,
            keyed("k1", wider.clone()),
            move |call| Box::pin(async move { VaultHandlers::update(&*first, call).await }),
            sanctum::unrepeatable,
        )
        .await
    };
    assert_eq!(why(widens().await), no_room);
    // Nothing is written of any of them until there is room, and nothing of
    // its key is kept then.
    assert_eq!(testing::decided(&home.sanctum).await.len(), since);
    home.has_room(true);
    assert_eq!(testing::tallied(&home.sanctum).await, 1);
    let written = testing::decided(&home.sanctum).await.split_off(since);
    let written: Vec<_> = written.into_iter().map(|it| (it.idem, it.ended)).collect();
    assert_eq!(written, [(None, Some(Err(Class::Unavailable)))]);
    let widened = at(Class::Forbidden, "binding_widened", Stage::Handler);
    assert_eq!(why(widens().await), widened);
    home.depletes();
    // Nothing was asked of the teller for what was refused.
    assert_eq!(home.teller.asked().len(), asked);
    home.seals();
    let narrowed = json!({ "entry": KEY, "destination": to() });
    let updated = json!({ "updated": { "entry": KEY, "revision": 2 } });
    assert_eq!(answer(home.update(&me, narrowed).await), updated);
    let known = home.known(&me, KEY).await.1.unwrap();
    assert_eq!((known.revision, known.name.as_str()), (2, "OpenAI"));
    answer(home.revoke(&me, KEY).await);
}

/// A credential that a restore suspended is narrowed on a depleted home as
/// one that is live is, and waits for its person all the same. One that
/// ended is not, and nothing else is changed of either.
#[tokio::test]
async fn a_depleted_home_narrows_a_suspended_credential_and_none_that_ended() {
    let home = home();
    let me = home.alice().await;
    let suspended = VaultEntry {
        live: false,
        ..lendable("Work", BOT, 3)
    };
    home.keeps_key(&me, suspended).await;
    home.keeps_key(&me, lendable("OpenAI", KEY, 1)).await;
    answer(home.revoke(&me, KEY).await);
    let asked = home.teller.asked().len();
    home.depletes();
    let to = || to_paths(&["/v1/chat"]);
    let no_room = at(Class::Unavailable, "storage_depleted", Stage::Room);
    for change in [
        json!({ "entry": BOT, "destination": to_paths(&["/v1"]) }),
        json!({ "entry": BOT, "destination": to_paths(&["/v1", "/v2"]) }),
        json!({ "entry": BOT, "name": "Mine", "destination": to() }),
        json!({ "entry": BOT, "default": true, "destination": to() }),
        json!({ "entry": KEY, "destination": to() }),
    ] {
        assert_eq!(why(home.update(&me, change).await), no_room);
    }
    assert_eq!(home.teller.asked().len(), asked);
    home.seals();
    let narrowed = json!({ "entry": BOT, "destination": to() });
    let updated = json!({ "updated": { "entry": BOT, "revision": 4 } });
    assert_eq!(answer(home.update(&me, narrowed).await), updated);
    let now = home.whole(&me, BOT).await;
    let said = [
        &now["state"],
        &now["revision"],
        &now["name"],
        &now["destination"],
    ];
    let expected = [json!("suspended"), json!(4), json!("Work"), to()];
    assert_eq!(said.map(Value::clone), expected);
}

/// A credential that ended gives its name back, to a new one and to one that
/// is renamed. One that is there keeps its own.
#[tokio::test]
async fn a_name_is_free_again_once_its_credential_ended() {
    let home = home();
    let me = home.alice().await;
    let again = a_key("OpenAI", "api_key", BOT, 1);
    let card = asked(home.put(&me, raw(again.clone())).await);
    answer(home.signs(&me, &alice(), card).await);
    // Another took the name meanwhile.
    home.keeps_key(&me, lendable("OpenAI", KEY, 1)).await;
    let taken = at(Class::Conflict, "entry_taken", Stage::Handler);
    let stored = home.put(&me, with(card, again.clone())).await;
    assert_eq!(why(stored), taken);
    // The signature was not used up, and is good once the name is.
    answer(home.revoke(&me, KEY).await);
    home.seals();
    answer(home.put(&me, with(card, again)).await);
    let third = "ent_01a09fee-045b-770b-b745-a62792bb8797";
    home.keeps_key(&me, lendable("Another", third, 1)).await;
    answer(home.revoke(&me, BOT).await);
    let renamed = json!({ "entry": third, "name": "OpenAI" });
    answer(home.update(&me, renamed).await);
    assert_eq!(home.known(&me, third).await.1.unwrap().name, "OpenAI");
}

/// What a sender signs is held to the secret its standing names, as the
/// home's rows have both: one that acts no more, and one whose secret is
/// not there, are refused alike before the teller is asked.
#[tokio::test]
async fn a_standings_secret_is_the_one_its_rows_name() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let webhook = home
        .mints(person, sanctum::authority::StandingKind::Webhook)
        .await;
    let secret = VaultEntry {
        name: "Signs".to_owned(),
        ..lendable("Signs", KEY, 3)
    };
    let kind = CredentialKind::Signing;
    testing::store(&home.sanctum, person, kind, secret).await;
    let verify = async || {
        let given = PresentedMac::new(vec![1]);
        let custody = home.sanctum.custody();
        let verified = custody.verify(webhook, MacScheme::HmacSha256, b"{}", &given);
        verified.await.map(|it| it.standing())
    };
    let unsigned = verify().await.unwrap_err();
    assert_eq!(
        (unsigned.class, unsigned.reason.as_str()),
        (Class::Unauthenticated, "signature_refused")
    );
    let entry = EntryId::parse(KEY).unwrap();
    let bound = home.own(person, move |tx, standings, me| {
        standings.sign_with(tx, me, webhook, entry)
    });
    bound.await.unwrap();
    assert_eq!(verify().await, Ok(webhook));
    let asked = home.teller.asked();
    let [(Job::Verify { binding, .. }, body)] = &asked[..] else {
        panic!("the teller was asked once")
    };
    assert_eq!(
        (binding.entry, binding.revision, binding.kind),
        (entry, 3, kind)
    );
    assert_eq!(body, b"{}");
    // Of one that is paused, one whose secret ended, and one that never was.
    home.suspends(person, webhook).await.unwrap();
    assert_eq!(verify().await, Err(unsigned.clone()));
    let nobody = StandingId::mint(1, [9; 10]);
    let given = PresentedMac::new(vec![1]);
    let custody = home.sanctum.custody();
    let verified = custody.verify(nobody, MacScheme::HmacSha256, b"{}", &given);
    assert_eq!(verified.await.map(|it| it.standing()), Err(unsigned));
    assert_eq!(home.teller.asked().len(), 1);
}

/// Whoever replaces a signing secret is shown each webhook whose senders sign
/// with it, by its title: it goes on with the new one, whether it acts or is
/// paused, or stops where the new one signs nothing. One that has ended, and one
/// that another secret signs for, are on no card. The signature is for just
/// those.
#[tokio::test]
async fn a_replaced_signing_secret_names_the_webhooks_it_signs_for() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let kind = CredentialKind::Signing;
    for (entry, name) in [(KEY, "Signs"), (BOT, "Other")] {
        testing::store(&home.sanctum, person, kind, lendable(name, entry, 1)).await;
    }
    let webhook = async |title: &str, entry: &str| {
        let id = home
            .mints(person, sanctum::authority::StandingKind::Webhook)
            .await;
        let entry = EntryId::parse(entry).unwrap();
        let bound = home.own(person, move |tx, standings, me| {
            standings.sign_with(tx, me, id, entry)
        });
        bound.await.unwrap();
        let mut called = home.open.called.lock().unwrap();
        called.insert(id, title.to_owned());
        id
    };
    let pushes = webhook("Pushes", KEY).await;
    let paused = webhook("Issues", KEY).await;
    home.suspends(person, paused).await.unwrap();
    let ended = webhook("Ended", KEY).await;
    let gone = home.own(person, move |tx, standings, me| {
        standings.revoke(tx, me, ended)
    });
    gone.await.unwrap();
    webhook("Another's", BOT).await;

    let stores = |kind: &str| {
        let mut put = a_key("Signs", kind, KEY, 2);
        if kind == "signing" {
            put.as_object_mut().unwrap().remove("destination");
        }
        put
    };
    let on = "Webhooks and chats that keep working";
    let stops = "Webhooks and chats that stop until you set them up again";
    let named = format!("Webhook “Issues” ({paused}), Webhook “Pushes” ({pushes})");
    let says = async |card| {
        let facts = home.card(&me, card).await.facts;
        [on, stops].map(|label| {
            let said = facts.iter().find(|fact| fact.label == label);
            said.map(|fact| fact.value.clone())
        })
    };
    let card = asked(home.put(&me, raw(stores("chat"))).await);
    assert_eq!(says(card).await, [None, Some(named.clone())]);
    let card = asked(home.put(&me, raw(stores("signing"))).await);
    assert_eq!(says(card).await, [Some(named.clone()), None]);

    // One that was made since is on another card, and was on none before.
    answer(home.signs(&me, &alice(), card).await);
    let since = webhook("Since", KEY).await;
    let again = asked(home.put(&me, with(card, stores("signing"))).await);
    assert_ne!(again, card);
    let named = format!("{named}, Webhook “Since” ({since})");
    assert_eq!(says(again).await, [Some(named), None]);
    answer(home.signs(&me, &alice(), again).await);
    home.seals();
    answer(home.put(&me, with(again, stores("signing"))).await);

    // However many there are it can be replaced: as many as there is room for
    // are named, and the rest are counted.
    for number in 0..80 {
        webhook(&format!("Hook {number}"), KEY).await;
    }
    let mut third = stores("signing");
    third["revision"] = json!(3);
    let card = asked(home.put(&me, raw(third.clone())).await);
    let facts = home.card(&me, card).await.facts;
    let said = facts.iter().filter(|fact| fact.label == on);
    let said: Vec<_> = said.map(|fact| fact.value.as_str()).collect();
    let said = said.join(", ");
    let (named, more) = said.rsplit_once(", ").unwrap();
    let named = named.split("), ").count();
    assert!(named > 20, "{said}");
    assert_eq!(more, format!("{} more", 83 - named));
    // It is for every one of them, also for one it only counted.
    answer(home.signs(&me, &alice(), card).await);
    webhook("Late", KEY).await;
    let again = asked(home.put(&me, with(card, third.clone())).await);
    assert_ne!(again, card);
    answer(home.signs(&me, &alice(), again).await);
    home.seals();
    answer(home.put(&me, with(again, third)).await);
}

#[tokio::test]
async fn a_standing_whose_secret_ended_is_signed_for_by_nothing() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let webhook = home
        .mints(person, sanctum::authority::StandingKind::Webhook)
        .await;
    let secret = lendable("Signs", KEY, 1);
    testing::store(&home.sanctum, person, CredentialKind::Signing, secret).await;
    let entry = EntryId::parse(KEY).unwrap();
    let bound = home.own(person, move |tx, standings, me| {
        standings.sign_with(tx, me, webhook, entry)
    });
    bound.await.unwrap();
    answer(home.revoke(&me, KEY).await);
    let given = PresentedMac::new(vec![1]);
    let custody = home.sanctum.custody();
    let verified = custody.verify(webhook, MacScheme::HmacSha256, b"{}", &given);
    let refused = verified.await.map(|it| it.standing()).unwrap_err();
    assert_eq!(refused.reason.as_str(), "signature_refused");
    assert!(home.teller.asked().is_empty());
}

/// What a reader was shown is masked as it was sealed then, however the
/// credential was replaced since: the teller opens each envelope under the
/// very binding it was sealed for. Once it ended there is nothing to mask
/// it by, and what its reader still says is refused.
#[tokio::test]
async fn a_mask_is_of_every_revision_that_was_shown() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let mut key = a_key("OpenAI", "api_key", KEY, 1);
    key["disclosable"] = json!(true);
    home.stores(&me, key).await;
    let reader = |attempt| Reader::Attempt {
        run: RunId::mint(1, [1; 10]),
        attempt: Generation::new(attempt).unwrap(),
    };
    let shows = async |number: u64, field: &str| {
        let line = || Line {
            kind: LineKind::Secret {
                need: "openai".to_owned(),
                field: field.to_owned(),
                addresses: Vec::new(),
                to: reader(1),
            },
            ..http(RunId::mint(1, [1; 10]), person, number, "a reagent")
        };
        let card = asked_card(home.checks(line()).await);
        answer(home.says(&me, card, "allow_once").await);
        let shown = home.checks(line()).await;
        assert!(matches!(shown, Checked::Allowed(_)));
    };
    let masks = async |attempt| {
        let _ = home.teller.clone().answers(Ok(Answer::Masking));
        let raw = Source::new(testing::Listed([Raw::Data(b"said".to_vec())].into()));
        home.sanctum.custody().mask(reader(attempt), raw).await
    };
    shows(1, "value").await;
    // Two fields of one revision are one envelope.
    shows(2, "other").await;
    let resealed = Answer::Sealed {
        envelope: Envelope("narrower".to_owned()),
    };
    let _ = home.teller.clone().answers(Ok(resealed));
    let change = json!({ "entry": KEY, "destination": to_paths(&["/v1"]) });
    answer(home.update(&me, change).await);
    shows(3, "value").await;

    assert!(masks(1).await.is_ok());
    let asked = home.teller.asked();
    let sealed: Vec<_> = asked
        .iter()
        .filter_map(|(job, _)| match job {
            Job::Seal { binding, .. } => Some(((**binding).clone(), SEALED)),
            Job::Rewrap { narrower, .. } => Some(((**narrower).clone(), "narrower")),
            _ => None,
        })
        .collect();
    assert_eq!(sealed.len(), 2);
    let Some((Job::Mask { disclosed, .. }, _)) = asked.last() else {
        panic!("it was masked")
    };
    let disclosed: Vec<_> = disclosed
        .iter()
        .map(|held| ((*held.binding).clone(), held.envelope.0.as_str()))
        .collect();
    assert_eq!(disclosed, sealed);
    // Another attempt was shown nothing, and has nothing to mask.
    let nothing = masks(2).await.map(drop).unwrap_err();
    assert_eq!(nothing.reason.as_str(), "nothing_disclosed");

    answer(home.revoke(&me, KEY).await);
    let asked = home.teller.asked().len();
    let ended = masks(1).await.map(drop).unwrap_err();
    assert_eq!(
        (ended.class, ended.reason.as_str()),
        (Class::Conflict, "shown_credential_ended")
    );
    assert_eq!(home.teller.asked().len(), asked);
}

/// What is sealed of a credential goes in the commit that ends it, whoever
/// was shown it and at whichever revision: a file that is copied after has
/// nothing of it to open. Another's stays.
#[tokio::test]
async fn a_credential_that_ended_leaves_nothing_sealed() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let (person, entry) = (person_of(&me), EntryId::parse(KEY).unwrap());
    home.keeps_key(&me, lendable("Another", BOT, 1)).await;
    let beside = vec![(EntryId::parse(BOT).unwrap(), 1)];
    for revision in [1, 2, 3] {
        home.stores(&me, a_key("OpenAI", "api_key", KEY, revision))
            .await;
        if revision < 3 {
            let reader = Reader::Attempt {
                run: RunId::mint(1, [1; 10]),
                attempt: Generation::new(revision).unwrap(),
            };
            shown_to(&home.sanctum, person, &reader, (entry, revision)).await;
        }
    }
    let (kept, readers) = sealed(&home.sanctum, person).await;
    let all = [(entry, 1), (entry, 2), (entry, 3)];
    assert_eq!(kept, [&all[..], &beside[..]].concat());

    answer(home.revoke(&me, KEY).await);
    // Who was shown it stays written.
    assert_eq!(
        sealed(&home.sanctum, person).await,
        (beside, readers.clone())
    );
    assert_eq!(readers.len(), 2);
    let listed = home.whole(&me, KEY).await;
    assert_eq!(listed["state"], "revoked");
}

/// A revision that was replaced is kept for whoever was shown it, and for
/// nobody else: a key that was changed is not in the home under its old
/// secret, nor one that was narrowed under what it was good for before.
#[tokio::test]
async fn a_replaced_revision_is_kept_only_for_who_was_shown_it() {
    let home = home();
    let me = home.alice().await;
    let (person, entry) = (person_of(&me), EntryId::parse(KEY).unwrap());
    let kept = async || sealed(&home.sanctum, person).await.0;
    let first = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    answer(home.signs(&me, &alice(), first).await);
    home.seals();
    let put = || RawCall {
        idem: Some("the-first".to_owned()),
        ..with(first, a_key("OpenAI", "api_key", KEY, 1))
    };
    let stored = answer(home.put(&me, put()).await);
    assert_eq!(kept().await, [(entry, 1)]);
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 2)).await;
    assert_eq!(kept().await, [(entry, 2)]);
    let reader = Reader::Attempt {
        run: RunId::mint(1, [2; 10]),
        attempt: Generation::FIRST,
    };
    shown_to(&home.sanctum, person, &reader, (entry, 2)).await;
    home.seals();
    let change = json!({ "entry": KEY, "destination": to_paths(&["/v1"]) });
    answer(home.update(&me, change).await);
    assert_eq!(kept().await, [(entry, 2), (entry, 3)]);
    // The call that stored the first is answered as it was, though what it
    // stored was replaced and then ended.
    assert_eq!(answer(home.put(&me, put()).await), stored);
    answer(home.revoke(&me, KEY).await);
    assert_eq!(kept().await, []);
    assert_eq!(answer(home.put(&me, put()).await), stored);
}
