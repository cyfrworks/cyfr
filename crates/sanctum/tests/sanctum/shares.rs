// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What may be shared and with whom, asked of the operations themselves over
//! a home's own rows, and what a test's gates say of shares and of the vault.
//! The gate here has everyone's changes confirmed; that a share is signed
//! for, and what it opens, is a home's own to prove (`tests/home/shares.rs`).

use std::sync::Arc;

use arca::{AthanorRead, Lane};
use prima::digest::Digest;
use prima::placement::Placement;
use prima::teller::{Answer, CredentialKind, Envelope, Job};
use prima::{Class, EntryId, EntryRef, PersonId, Reason, Refusal, ShareId, SharedThreadId, Stage};
use sanctum::ops::{
    ShareAudience, ShareCreate, ShareCreateArgs, ShareHandlers, ShareList, ShareRevoke,
    VaultHandlers, VaultPut,
};
use sanctum::testing::{self, AllowGate, FakeCustody, Parts, RefuseGate, Rights, people};
use sanctum::{EntryFacts, Outcome, RawCall, Sanctum, VaultEntry, unrepeatable};
use serde_json::{Value, json, value::to_raw_value};

const KEY: &str = "ent_01a09fee-045b-770b-b745-a62792bb8798";
const OTHER: &str = "ent_01a09fee-045b-770b-b745-a62792bb8799";
const REAGENT: &str = "r:local.weather-lookup";
const TINCTURE: &str = "t:local.weather-lookup";

/// Everyone has the one reagent, and a tincture of the same name.
struct OneOfEach;

impl EntryFacts for OneOfEach {
    fn manifest(
        &self,
        _rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<Digest>, Refusal> {
        let held = [REAGENT, TINCTURE].contains(&&*entry.to_string());
        Ok(held.then(|| Digest::of(b"its manifest")))
    }
}

/// A home whose rows have the first two of `people()` in them: one who
/// shares, and one others share with.
struct Rows {
    sanctum: Arc<Sanctum>,
    teller: FakeCustody,
    owner: PersonId,
    other: PersonId,
}

impl Rows {
    async fn new() -> Self {
        let teller = FakeCustody::default();
        let sanctum = AllowGate::default().sanctum(Parts {
            entries: Arc::new(OneOfEach),
            custody: teller.custody(),
            ..Parts::default()
        });
        let [owner, other, _] = people().seated;
        for person in [owner, other] {
            testing::resident(&sanctum, person).await;
        }
        Self {
            sanctum: Arc::new(sanctum),
            teller,
            owner,
            other,
        }
    }

    async fn share(&self, person: PersonId, args: Value) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<ShareCreate>(
            &testing::person(person),
            raw(args),
            move |call| Box::pin(async move { ShareHandlers::create(&*first, call).await }),
            unrepeatable,
        )
        .await
    }

    async fn audience(&self, person: PersonId, share: ShareId, audience: Value) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<ShareAudience>(
            &testing::person(person),
            raw(json!({ "share": share, "audience": audience })),
            move |call| Box::pin(async move { ShareHandlers::audience(&*first, call).await }),
            unrepeatable,
        )
        .await
    }

    async fn unshare(&self, person: PersonId, share: ShareId) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<ShareRevoke>(
            &testing::person(person),
            raw(json!({ "share": share })),
            move |call| Box::pin(async move { ShareHandlers::revoke(&*first, call).await }),
            unrepeatable,
        )
        .await
    }

    async fn list(&self, person: PersonId, args: Value) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<ShareList>(
            &testing::person(person),
            raw(args),
            move |call| Box::pin(async move { ShareHandlers::list(&*first, call).await }),
            unrepeatable,
        )
        .await
    }

    /// Stores a credential, as its form does.
    async fn put(&self, args: Value) -> Value {
        let sealed = Answer::Sealed {
            envelope: Envelope("sealed".to_owned()),
        };
        let _ = self.teller.clone().answers(Ok(sealed));
        let (first, me) = (self.sanctum.clone(), testing::person(self.owner));
        let gate = self.sanctum.gate();
        let stored = gate.answer::<VaultPut>(
            &me,
            raw(args),
            move |call| Box::pin(async move { VaultHandlers::put(&*first, call).await }),
            unrepeatable,
        );
        answer(stored.await)
    }

    async fn lends(&self, subject: &str, audience: Value) -> ShareId {
        let args = json!({ "subject": subject, "audience": audience });
        let args: ShareCreateArgs = serde_json::from_value(args).unwrap();
        testing::lend(&self.sanctum, self.owner, args).await
    }

    /// What is shared with `person`, as their list says it.
    async fn offered(&self, person: PersonId) -> Vec<Value> {
        let listed = answer(self.list(person, json!({})).await);
        listed["shares"]["offered"].as_array().unwrap().clone()
    }

    /// Asks to share `entry`, kept as a credential of `kind`, and says why
    /// that is refused. Nothing is shared.
    async fn refuses(kind: CredentialKind, entry: VaultEntry) -> &'static str {
        let rows = Self::new().await;
        testing::store(&rows.sanctum, rows.owner, kind, entry).await;
        let why = refusal(rows.share(rows.owner, everyone(KEY)).await);
        assert_eq!(
            (why.class, why.stage),
            (Class::InvalidArgument, Stage::Handler)
        );
        let listed = answer(rows.list(rows.owner, json!({})).await);
        assert_eq!(listed["shares"]["yours"], json!([]));
        REASONS
            .into_iter()
            .find(|reason| *reason == why.reason.as_str())
            .unwrap_or_else(|| panic!("{why:?}"))
    }
}

const REASONS: [&str; 4] = [
    "credential_disclosable",
    "credential_is_an_account",
    "credential_not_shareable",
    "credential_unbounded",
];

fn everyone(subject: &str) -> Value {
    json!({ "subject": subject, "audience": { "everyone": {} } })
}

fn raw(args: Value) -> RawCall {
    RawCall::new(to_raw_value(&args).unwrap().into())
}

fn answer(answered: Outcome) -> Value {
    let answered = answered.unwrap_or_else(|why| panic!("{why}"));
    serde_json::from_str(answered.get()).unwrap()
}

/// A refusal whole, so that two are compared by all they say.
fn refusal(answered: Outcome) -> Refusal {
    let refused = answered.map(drop).unwrap_err();
    refused.refusal().clone()
}

/// A credential that may be shared.
fn lendable() -> VaultEntry {
    VaultEntry {
        entry: EntryId::parse(KEY).unwrap(),
        revision: 1,
        name: "OpenAI".to_owned(),
        destination: serde_json::from_value(to(&["/v1"])).unwrap(),
        placement: Some(Placement::declared("authorization: Bearer {}")),
        disclosable: false,
        live: true,
        entered: 1,
        expires_at: None,
    }
}

fn to(paths: &[&str]) -> Value {
    json!({
        "hosts": ["api.example.com"], "scheme": "https", "port": 443, "methods": ["POST"],
        "paths": paths,
    })
}

#[tokio::test]
async fn a_credential_that_code_may_see_is_not_shared() {
    let seen = VaultEntry {
        disclosable: true,
        ..lendable()
    };
    let why = Rows::refuses(CredentialKind::ApiKey, seen).await;
    assert_eq!(why, "credential_disclosable");
}

#[tokio::test]
async fn an_account_is_not_shared() {
    let why = Rows::refuses(CredentialKind::Oauth, lendable()).await;
    assert_eq!(why, "credential_is_an_account");
}

#[tokio::test]
async fn a_credential_that_names_no_path_is_not_shared() {
    let mut unbounded = lendable();
    unbounded.destination.paths.clear();
    let why = Rows::refuses(CredentialKind::ApiKey, unbounded).await;
    assert_eq!(why, "credential_unbounded");
}

#[tokio::test]
async fn a_credential_that_names_no_method_is_not_shared() {
    let mut unbounded = lendable();
    unbounded.destination.methods.clear();
    let why = Rows::refuses(CredentialKind::ApiKey, unbounded).await;
    assert_eq!(why, "credential_unbounded");
}

#[tokio::test]
async fn a_credential_that_goes_with_no_runs_request_is_not_shared() {
    for kind in [
        CredentialKind::OauthClient,
        CredentialKind::Signing,
        CredentialKind::Registry,
        CredentialKind::Chat,
    ] {
        let why = Rows::refuses(kind, lendable()).await;
        assert_eq!(why, "credential_not_shareable", "{kind:?}");
    }
}

/// Another's credential, one that never was, one that waits for its person,
/// an entry they do not have, one that is no reagent and text that names
/// nothing are refused alike.
#[tokio::test]
async fn only_what_its_owner_has_is_shared() {
    let rows = Rows::new().await;
    let kind = CredentialKind::ApiKey;
    testing::store(&rows.sanctum, rows.owner, kind, lendable()).await;
    let suspended = VaultEntry {
        entry: EntryId::parse(OTHER).unwrap(),
        name: "Work".to_owned(),
        live: false,
        ..lendable()
    };
    testing::store(&rows.sanctum, rows.owner, kind, suspended).await;
    let refused = refusal(rows.share(rows.owner, everyone(OTHER)).await);
    assert_eq!(refused.class, Class::NotFound);
    assert_eq!(refused.reason.as_str(), "share_subject_not_found");
    assert_eq!(
        refusal(rows.share(rows.other, everyone(KEY)).await),
        refused
    );
    let never_was = EntryId::mint(1, [1; 10]).to_string();
    for subject in [&never_was, "r:local.nothing", TINCTURE, "anything"] {
        let answered = rows.share(rows.owner, everyone(subject)).await;
        assert_eq!(refusal(answered), refused, "{subject}");
    }
    for subject in [KEY, REAGENT] {
        answer(rows.share(rows.owner, everyone(subject)).await);
    }
    let bundle = VaultEntry {
        entry: EntryId::mint(1, [2; 10]),
        name: "Cloud".to_owned(),
        ..lendable()
    };
    let named = bundle.entry.to_string();
    testing::store(&rows.sanctum, rows.owner, CredentialKind::Bundle, bundle).await;
    answer(rows.share(rows.owner, everyone(&named)).await);
}

/// One's own self, someone who never was here and someone who is here no more
/// are one answer, and so are a thread only others sit in, one that closed and
/// one that never was. A changed audience is held to the same.
#[tokio::test]
async fn an_audience_is_someone_else_here_a_thread_its_owner_sits_in_or_everyone() {
    let rows = Rows::new().await;
    let (sanctum, owner) = (&rows.sanctum, rows.owner);
    let gone = PersonId::mint(1, [7; 10]);
    testing::resident(sanctum, gone).await;
    testing::deny(sanctum, gone).await;
    let [theirs, closed, own, nowhere] = [1, 2, 3, 4].map(|n| SharedThreadId::mint(1, [n; 10]));
    testing::seat(sanctum, theirs, rows.other).await;
    testing::seat(sanctum, closed, owner).await;
    testing::unseat(sanctum, closed, owner).await;
    testing::seat(sanctum, own, owner).await;
    let share = rows.lends(REAGENT, json!({ "everyone": {} })).await;

    let asks = async |audience: Value| {
        let args = json!({ "subject": REAGENT, "audience": audience });
        let made = rows.share(owner, args).await;
        let changed = rows.audience(owner, share, audience).await;
        match (made, changed) {
            (Ok(_), Ok(_)) => None,
            (made, changed) => {
                let why = refusal(made);
                assert_eq!(refusal(changed), why);
                Some(why)
            }
        }
    };
    let nobody = asks(json!({ "person": PersonId::mint(1, [8; 10]) })).await;
    let of = nobody.as_ref().map(|why| why.reason.as_str());
    assert_eq!(of, Some("person_not_found"));
    for person in [owner, gone] {
        assert_eq!(asks(json!({ "person": person })).await, nobody);
    }
    let unseated = asks(json!({ "thread": nowhere })).await;
    assert_eq!(
        unseated.as_ref().map(|why| why.class),
        Some(Class::NotFound)
    );
    for thread in [theirs, closed] {
        assert_eq!(asks(json!({ "thread": thread })).await, unseated);
    }
    for audience in [
        json!({ "person": rows.other }),
        json!({ "thread": own }),
        json!({ "everyone": {} }),
    ] {
        assert_eq!(asks(audience).await, None);
    }
}

/// Only its owner changes a share, ends it or is told of its use. Anyone
/// else, someone it is shared with too, is told what they are of one that
/// never was.
#[tokio::test]
async fn nobody_but_its_owner_learns_of_a_share_or_changes_it() {
    let rows = Rows::new().await;
    let share = rows.lends(REAGENT, json!({ "everyone": {} })).await;
    let never_was = ShareId::mint(1, [9; 10]);
    let missing = refusal(rows.unshare(rows.other, never_was).await);
    assert_eq!(missing.class, Class::NotFound);
    for share in [share, never_was] {
        let audience = json!({ "person": rows.owner });
        for refused in [
            rows.unshare(rows.other, share).await,
            rows.audience(rows.other, share, audience).await,
            rows.list(rows.other, json!({ "share": share })).await,
        ] {
            assert_eq!(refusal(refused), missing);
        }
    }
    let told = json!({ "share": share, "subject": REAGENT, "owner": rows.owner });
    assert_eq!(rows.offered(rows.other).await, [told]);
    let used = answer(rows.list(rows.owner, json!({ "share": share })).await);
    assert_eq!(used, json!({ "uses": { "share": share, "uses": [] } }));

    // One that ended is its owner's to see, and shared with nobody again.
    answer(rows.unshare(rows.owner, share).await);
    let everyone = json!({ "everyone": {} });
    let again = refusal(rows.audience(rows.owner, share, everyone).await);
    assert_eq!(again.reason.as_str(), "share_ended");
    let listed = answer(rows.list(rows.owner, json!({})).await);
    assert_eq!(listed["shares"]["yours"][0]["state"], "revoked");
    assert!(rows.offered(rows.other).await.is_empty());
}

/// A list says what is shared with someone as it is when they ask.
#[tokio::test]
async fn what_is_shared_with_a_thread_is_offered_to_who_sits_there() {
    let rows = Rows::new().await;
    let thread = SharedThreadId::mint(1, [1; 10]);
    testing::seat(&rows.sanctum, thread, rows.owner).await;
    let _ = rows.lends(REAGENT, json!({ "thread": thread })).await;
    let _ = rows.lends(REAGENT, json!({ "person": rows.owner })).await;
    assert!(rows.offered(rows.other).await.is_empty());
    testing::seat(&rows.sanctum, thread, rows.other).await;
    assert_eq!(rows.offered(rows.other).await.len(), 1);
    testing::unseat(&rows.sanctum, thread, rows.other).await;
    assert!(rows.offered(rows.other).await.is_empty());
}

/// What someone shares and what is shared with them are one list, in pages:
/// every share is on one of them, and none on two.
#[tokio::test]
async fn a_list_goes_on_where_its_last_page_ended() {
    let rows = Rows::new().await;
    let mut all = Vec::new();
    for number in 0..205 {
        let (owner, audience) = if number % 3 == 0 {
            (rows.other, json!({ "person": rows.owner }))
        } else {
            (rows.owner, json!({ "everyone": {} }))
        };
        let args = json!({ "subject": REAGENT, "audience": audience });
        let args: ShareCreateArgs = serde_json::from_value(args).unwrap();
        all.push(testing::lend(&rows.sanctum, owner, args).await);
    }
    let (mut args, mut seen, mut pages) = (json!({}), Vec::new(), Vec::new());
    loop {
        let page = answer(rows.list(rows.owner, args.clone()).await);
        let of = |list: &str| -> Vec<ShareId> {
            let listed = page["shares"][list].as_array().unwrap().iter();
            let ids = listed.map(|it| serde_json::from_value(it["share"].clone()).unwrap());
            ids.collect()
        };
        let mut both = [of("yours"), of("offered")].concat();
        both.sort();
        pages.push(both.len());
        args = json!({ "after": both.last() });
        seen.extend(both);
        if page["shares"]["more"] == false {
            break;
        }
    }
    all.sort();
    assert_eq!(pages, [100, 100, 5]);
    assert_eq!(seen, all);
}

/// A credential that is stored again and may then do more than others were
/// given is theirs no more, however it is stored afterwards. One bound to the
/// same or to less still is.
#[tokio::test]
async fn a_credential_stored_again_is_lent_for_no_more_than_it_was() {
    let bearer = Some("authorization: Bearer {}");
    let put = |revision: u64, kind: &str, paths: &[&str], placement, disclosable: bool| {
        let mut put = json!({
            "entry": KEY, "revision": revision, "name": "OpenAI", "kind": kind,
            "destination": to(paths), "disclosable": disclosable,
            "sealed": { "kid": "intake-1", "enc": "e".repeat(87), "ciphertext": "c".repeat(40) },
        });
        if let Some(placement) = placement {
            put["placement"] = json!(placement);
        }
        put
    };
    for (kind, paths, placement, disclosable, lent) in [
        ("api_key", &["/v1"][..], bearer, false, true),
        ("api_key", &["/v1/chat"], bearer, false, true),
        ("bundle", &["/v1"], bearer, false, true),
        ("api_key", &["/v1", "/v2"], bearer, false, false),
        ("api_key", &[], bearer, false, false),
        ("api_key", &["/v1"], Some("x-api-key: {}"), false, false),
        ("api_key", &["/v1"], bearer, true, false),
        ("signing", &["/v1"], None, false, false),
    ] {
        let rows = Rows::new().await;
        rows.put(put(1, "api_key", &["/v1"], bearer, false)).await;
        answer(rows.share(rows.owner, everyone(KEY)).await);
        assert_eq!(rows.offered(rows.other).await.len(), 1);
        rows.put(put(2, kind, paths, placement, disclosable)).await;
        let on = format!("{kind} {paths:?} {placement:?} {disclosable}");
        assert_eq!(
            rows.offered(rows.other).await.len(),
            usize::from(lent),
            "{on}"
        );
        rows.put(put(3, "api_key", &["/v1"], bearer, false)).await;
        let still = rows.offered(rows.other).await.len();
        assert_eq!(still, usize::from(lent && paths == ["/v1"]), "{on}");
    }
}

/// The form stores every kind of credential a person enters, each bound as
/// what it is. An account is not entered at all, and a client at a provider
/// is an administrator's to enter, who no gate of a test's has.
#[tokio::test]
async fn each_kind_that_is_entered_is_stored_as_what_it_is() {
    let put = |kind: &str| {
        let mut put = json!({
            "entry": KEY, "revision": 1, "name": "It", "kind": kind,
            "destination": to(&["/v1"]), "disclosable": false,
            "sealed": { "kid": "intake-1", "enc": "e".repeat(87), "ciphertext": "c".repeat(40) },
        });
        if kind != "signing" {
            put["placement"] = json!("authorization: Bearer {}");
        }
        put
    };
    for kind in ["api_key", "bundle", "registry", "chat", "signing"] {
        let rows = Rows::new().await;
        rows.put(put(kind)).await;
        let asked = rows.teller.asked();
        let [(Job::Seal { binding, .. }, _)] = &asked[..] else {
            panic!("one secret was sealed");
        };
        assert_eq!(serde_json::to_value(binding.kind).unwrap(), kind);
        let (first, me) = (rows.sanctum.clone(), testing::person(rows.owner));
        let gate = rows.sanctum.gate();
        let listed = gate.answer::<sanctum::ops::VaultList>(
            &me,
            raw(json!({ "entry": KEY })),
            move |call| Box::pin(async move { VaultHandlers::list(&*first, call).await }),
            unrepeatable,
        );
        assert_eq!(answer(listed.await)["entry"]["entry"]["kind"], kind);
    }
    let rows = Rows::new().await;
    let gate = rows.sanctum.gate();
    let me = testing::person(rows.owner);
    let refused = gate.admit::<VaultPut>(&me, raw(put("oauth"))).await;
    let refused = refused.map(drop).unwrap_err();
    assert_eq!(refused.stage(), Stage::Shaped);
}

/// A test's gate keeps the shares and the credentials a test tells it of: a
/// share ends with what it is of, however that ends, and one that names
/// nothing with neither.
#[tokio::test]
async fn a_tests_gate_ends_a_share_with_what_it_is_of() {
    let gate = AllowGate::default();
    let rights: Rights = gate.rights.clone();
    let sanctum = Arc::new(gate.sanctum(Parts::default()));
    let [owner, other, _] = people().seated;
    let [credential, reagent, unnamed] = [1, 2, 3].map(|n| ShareId::mint(1, [n; 10]));
    let enters = async || {
        let mut entered = Vec::new();
        for share in [credential, reagent, unnamed] {
            let shares = sanctum.shares();
            let used = sanctum.store().write(Lane::Normal, move |tx| {
                let used = shares.enter(tx, other, share)?;
                shares.count(tx, &used)
            });
            entered.push(used.await.is_ok());
        }
        entered
    };
    assert_eq!(enters().await, [false, false, false]);
    rights.keep(owner, lendable());
    rights.share_of(credential, owner, KEY, [other]);
    rights.share_of(reagent, owner, "r:local.weather-lookup:0.5.0", [other]);
    rights.share(unnamed, owner, [other]);
    assert_eq!(enters().await, [true, true, true]);

    // Everything here takes the grant of a call of the owner's own.
    let removes = async |person: PersonId, subject: &'static str| {
        let args = json!({ "share": unnamed });
        let caller = testing::person(person);
        let call = sanctum.gate().admit::<ShareRevoke>(&caller, raw(args));
        let (call, vault, shares) = (call.await.unwrap(), sanctum.vault(), sanctum.shares());
        let removed = sanctum.store().write(Lane::Control, move |tx| {
            let grant = call.enter(tx)?;
            match EntryId::parse(subject) {
                Ok(entry) => vault.revoke(tx, &grant, entry)?,
                Err(_) => shares.revoke_of(tx, &grant, subject)?,
            }
            let entry = EntryId::parse(KEY).unwrap();
            Ok::<_, Refusal>((vault.entries(tx, &grant)?, vault.entry(tx, &grant, entry)?))
        });
        removed.await
    };
    // What another person removes is theirs.
    assert_eq!(removes(other, REAGENT).await, Ok((Vec::new(), None)));
    let not_theirs = removes(other, KEY).await.unwrap_err();
    assert_eq!(not_theirs.class, Class::NotFound);
    assert_eq!(enters().await, [true, true, true]);

    let kept = Ok((vec![lendable()], Some(lendable())));
    assert_eq!(removes(owner, REAGENT).await, kept);
    assert_eq!(enters().await, [true, false, true]);
    assert_eq!(removes(owner, KEY).await, Ok((Vec::new(), None)));
    assert_eq!(enters().await, [false, false, true]);
    assert_eq!(removes(owner, KEY).await, Err(not_theirs));
}

/// A gate that refuses refuses whoever comes by a share too, as it was told.
#[tokio::test]
async fn a_refusing_gate_opens_no_share() {
    let why = Refusal::new(Class::Forbidden, Reason::new("told_so"), "No.");
    let sanctum = RefuseGate(why.clone()).sanctum(Parts::default());
    let (shares, person) = (sanctum.shares(), people().seated[0]);
    let entered = sanctum.store().read(move |tx| {
        let used = shares.enter(tx, person, ShareId::mint(1, [1; 10]))?;
        Ok::<_, Refusal>(used.owner())
    });
    assert_eq!(entered.await, Err(why));
}
