// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What everyone of a home is called: the name their account holds at the
//! registry, as the home read it there.

use sanctum::ops::{AthanorGet, AthanorHandlers, SharedThreadEveryone, SharedThreadHandlers};
use sanctum::testing::{by_device, comes, neighbour, reads_names};

use super::door::{invites, signed};
use super::*;

const DAY_MS: u64 = 24 * 60 * MINUTE_MS;

impl Home {
    /// Everyone of the home as `caller` is told of them, every page of it.
    async fn everyone(&self, caller: &Caller) -> Vec<Value> {
        let mut all: Vec<Value> = Vec::new();
        loop {
            let after = all.last().map(|last| last["person"].clone());
            let args = after.map_or_else(|| json!({}), |after| json!({ "after": after }));
            let first = self.sanctum.clone();
            let gate = self.sanctum.gate();
            let asked = gate.answer::<SharedThreadEveryone>(
                caller,
                raw(args),
                move |call| Box::pin(async move { first.everyone(call).await }),
                sanctum::unrepeatable,
            );
            let page = answer(asked.await)["everyone"].take();
            all.extend(page["people"].as_array().unwrap().iter().cloned());
            if page["more"] == json!(false) {
                return all;
            }
        }
    }

    /// What `caller` is told they are called themselves, with who they are:
    /// no name at all until the registry has answered of them, and then the
    /// one their account holds, or that it holds none.
    async fn own_name(&self, caller: &Caller) -> (Value, Option<Option<String>>) {
        let who = self.said_of(caller).await;
        let name = who
            .get("name")
            .map(|name| name.as_str().unwrap().to_owned());
        let read = who["name_read"].as_bool().unwrap();
        assert!(read || name.is_none(), "a name is one the registry gave");
        (who["person"].clone(), read.then_some(name))
    }

    /// All that `caller` is told of who they are here.
    async fn said_of(&self, caller: &Caller) -> Value {
        let first = self.sanctum.clone();
        let asked = self.sanctum.gate().answer::<AthanorGet>(
            caller,
            raw(json!({})),
            move |call| Box::pin(async move { first.get(call).await }),
            sanctum::unrepeatable,
        );
        answer(asked.await)["athanor"].take()
    }

    /// What `caller` is told `person` is called.
    async fn name_of(&self, caller: &Caller, person: PersonId) -> Option<String> {
        let everyone = self.everyone(caller).await;
        let found = everyone.iter().find(|one| one["person"] == json!(person));
        let name = found.expect("they are of the home").get("name");
        name.map(|name| name.as_str().unwrap().to_owned())
    }
}

/// Someone of the home beside whoever signed in, whom it follows as it does
/// them: `neighbour-<number>.dir.test`.
async fn here(home: &Home, number: u64) -> PersonId {
    let person = neighbour(&home.sanctum, number).await;
    comes(&home.sanctum, person).await;
    person
}

/// Whoever came in by an invitation is told who invited them, by their id as
/// everybody is named: while that one is let in and their athanor lives, and
/// nobody otherwise. The account is said to the host alone, by a read of its
/// own.
#[tokio::test(start_paused = true)]
async fn whoever_was_invited_is_told_by_whom_and_the_host_their_account() {
    use sanctum::ops::{SessionHandlers, SessionWhose};
    let home = home();
    home.directory.names(&alice().identifier, "alice");
    let me = home.alice().await;
    let (_, code) = invites(&home, &me).await;
    let joins = signed(&home, &bob()).await;
    let (people, code) = (home.sanctum.people(), Secret::new(code));
    let opened = people.join(joins, &code).await.unwrap();
    let guest = super::door::caller_of(&home, opened).await;
    let theirs = home.said_of(&guest).await;
    assert_eq!(theirs["invited_by"], json!(person_of(&me)));
    assert_eq!(theirs.get("account"), None, "it is the host's to read");
    let first = home.sanctum.clone();
    let asked = home.sanctum.gate().answer::<SessionWhose>(
        &guest,
        raw(json!({})),
        move |call| Box::pin(async move { SessionHandlers::whose(&*first, call).await }),
        sanctum::unrepeatable,
    );
    let whose = answer(asked.await);
    assert_eq!(whose["whose"]["account"], json!(bob().identifier));
    // Whoever set the home up was invited by nobody, and neither was one
    // who came by another way.
    assert_eq!(home.said_of(&me).await.get("invited_by"), None);
    let other = here(&home, 1).await;
    assert_eq!(
        home.said_of(&by_device(other)).await.get("invited_by"),
        None
    );
    // Who invited them is let in no more: there is nobody to ask.
    testing::deny(&home.sanctum, person_of(&me)).await;
    assert_eq!(home.said_of(&guest).await.get("invited_by"), None);
}

/// These people in the order of their ids, each with the name given.
fn listed(mut people: Vec<(PersonId, Option<&str>)>) -> Vec<Value> {
    people.sort_by_key(|(person, _)| person.to_string());
    let one = |(person, name): (PersonId, Option<&str>)| match name {
        Some(name) => json!({ "person": person, "name": name }),
        None => json!({ "person": person }),
    };
    people.into_iter().map(one).collect()
}

#[tokio::test(start_paused = true)]
async fn everyone_the_home_lets_in_is_told_by_the_name_their_account_holds() {
    let home = home();
    home.directory.names(&alice().identifier, "alice");
    home.directory.names("neighbour-2.dir.test", "gone");
    let me = home.alice().await;
    let a = person_of(&me);
    let nameless = here(&home, 1).await;
    let gone = here(&home, 2).await;

    // Nobody is called anything before the registry was asked.
    let unread = listed(vec![(a, None), (nameless, None), (gone, None)]);
    assert_eq!(home.everyone(&me).await, unread);
    assert_eq!(home.own_name(&me).await, (json!(a), None));
    reads_names(&home.sanctum).await;
    // Each is told their own name where they are told who they are, and
    // nobody else's. One that holds none is told so: that is another thing
    // than not having been asked of yet.
    assert_eq!(
        home.own_name(&me).await,
        (json!(a), Some(Some("alice".into())))
    );
    let theirs = home.own_name(&by_device(nameless)).await;
    assert_eq!(theirs, (json!(nameless), Some(None)));
    let theirs = home.own_name(&by_device(gone)).await;
    assert_eq!(theirs, (json!(gone), Some(Some("gone".into()))));
    let read = listed(vec![
        (a, Some("alice")),
        (nameless, None),
        (gone, Some("gone")),
    ]);
    assert_eq!(home.everyone(&me).await, read);
    // Whoever is of the home is told the same, an administrator or not.
    assert_eq!(home.everyone(&by_device(nameless)).await, read);

    // Whoever the home lets in no more is none of them.
    testing::deny(&home.sanctum, gone).await;
    let left = listed(vec![(a, Some("alice")), (nameless, None)]);
    assert_eq!(home.everyone(&me).await, left);
    // An administrator alone is told what they were called, to know whom they
    // would let back in.
    let known = super::door::door(&home, &me, "people").await;
    let known = known.as_array().unwrap().iter().map(|it| {
        let out = it["admitted"] == false;
        (it["person"].clone(), it["name"].clone(), out)
    });
    let known: Vec<_> = known.collect();
    assert_eq!(known.len(), 3);
    assert!(known.contains(&(json!(gone), json!("gone"), true)));
    assert!(known.contains(&(json!(nameless), Value::Null, false)));
    let asks = raw(json!({ "show": "people" }));
    let member = home.asks(&by_device(nameless), "door.list", asks).await;
    assert_eq!(why(member).0, Class::NotFound);
}

#[tokio::test(start_paused = true)]
async fn a_name_stands_for_a_day_and_is_then_read_again() {
    let home = home();
    let account = alice().identifier;
    home.directory.names(&account, "alice");
    let me = home.alice().await;
    let a = person_of(&me);
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), std::slice::from_ref(&account));

    // Within the day the registry is asked nothing, though they sign in again.
    home.directory.unnames(&account);
    home.clock.advance_ms(DAY_MS - 1);
    home.alice().await;
    reads_names(&home.sanctum).await;
    assert!(home.directory.named().is_empty());
    assert_eq!(home.name_of(&me, a).await.as_deref(), Some("alice"));

    // After it, a name the registry took back is theirs no more.
    home.clock.advance_ms(1);
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), [account]);
    assert_eq!(home.name_of(&me, a).await, None);
}

#[tokio::test(start_paused = true)]
async fn whoever_signs_in_without_a_name_is_asked_of_again_at_once() {
    let home = home();
    let account = alice().identifier;
    let me = home.alice().await;
    let a = person_of(&me);
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), std::slice::from_ref(&account));
    assert_eq!(home.name_of(&me, a).await, None);

    // That they hold none was read today, and stands until they come again.
    home.directory.names(&account, "alice");
    reads_names(&home.sanctum).await;
    assert!(home.directory.named().is_empty());
    home.alice().await;
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), [account]);
    assert_eq!(home.name_of(&me, a).await.as_deref(), Some("alice"));
}

/// What a registry answers of `account`, with these of its fields another.
fn answer_of(account: &str, other: &[(&str, &str)]) -> Vec<u8> {
    let mut answer = json!({
        "protocol": "cyfr-handle/v1", "registry": "dir.test", "handle": "mallory",
        "identifier": account, "directory": "https://dir.test",
    });
    for (field, value) in other {
        answer[*field] = json!(value);
    }
    answer.to_string().into_bytes()
}

#[tokio::test(start_paused = true)]
async fn a_registry_that_gives_no_answer_of_an_account_leaves_what_the_home_has() {
    let home = home();
    let account = alice().identifier;
    home.directory.names(&account, "alice");
    let me = home.alice().await;
    let a = person_of(&me);
    reads_names(&home.sanctum).await;
    home.clock.advance_ms(DAY_MS);
    home.directory.named();

    // One that cannot be reached.
    home.directory.reachable(false);
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), std::slice::from_ref(&account));
    assert_eq!(home.name_of(&me, a).await.as_deref(), Some("alice"));
    home.directory.reachable(true);

    // One whose answer is of another account, another registry's, names a
    // directory that is none, or holds what is no name.
    let bob = bob().identifier;
    for answer in [
        answer_of(&account, &[("identifier", &bob)]),
        answer_of(&account, &[("registry", "elsewhere.test")]),
        answer_of(&account, &[("directory", "https://dir.test?x=1")]),
        answer_of(&account, &[("handle", "Not A Name")]),
        b"not JSON".to_vec(),
    ] {
        home.directory.answers_of_name(&account, answer);
        reads_names(&home.sanctum).await;
        // It is asked again the next time, and until then nothing changed.
        assert_eq!(home.directory.named(), std::slice::from_ref(&account));
        assert_eq!(home.name_of(&me, a).await.as_deref(), Some("alice"));
    }
    // Its own answer of the account is the name from then on.
    home.directory
        .answers_of_name(&account, answer_of(&account, &[]));
    reads_names(&home.sanctum).await;
    assert_eq!(home.name_of(&me, a).await.as_deref(), Some("mallory"));
}

#[tokio::test(start_paused = true)]
async fn an_account_the_registry_does_not_answer_of_holds_nobody_else_up() {
    let home = home();
    let me = home.alice().await;
    let silent = here(&home, 1).await;
    let other = here(&home, 2).await;
    let [first, second] = [1, 2].map(|number| format!("neighbour-{number}.dir.test"));
    home.directory.names(&first, "one");
    home.directory.names(&second, "two");
    reads_names(&home.sanctum).await;
    home.clock.advance_ms(DAY_MS);
    home.directory.named();

    // The one that is not answered of comes before the other, and the other
    // is asked of all the same.
    home.directory.never_answers_of(&first);
    home.directory.unnames(&second);
    reads_names(&home.sanctum).await;
    let asked = home.directory.named();
    let place = |account: &String| asked.iter().position(|it| it == account).unwrap();
    assert!(place(&first) < place(&second));
    // What the home had of the one stays, and the other's is read.
    assert_eq!(home.name_of(&me, silent).await.as_deref(), Some("one"));
    assert_eq!(home.name_of(&me, other).await, None);
}

#[tokio::test(start_paused = true)]
async fn whoever_comes_in_while_the_registry_is_out_is_asked_of_once_it_is_back() {
    let home = home();
    let account = alice().identifier;
    let me = home.alice().await;
    reads_names(&home.sanctum).await;
    home.directory.named();

    // She took a name and comes in while the registry is out.
    home.directory.names(&account, "alice");
    home.alice().await;
    home.directory.reachable(false);
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), std::slice::from_ref(&account));
    // Once it is back she is asked of, though that she had none was read
    // today.
    home.directory.reachable(true);
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), std::slice::from_ref(&account));
    let named = home.name_of(&me, person_of(&me)).await;
    assert_eq!(named.as_deref(), Some("alice"));
}

#[tokio::test(start_paused = true)]
async fn whoever_the_home_does_not_follow_is_not_told_to_the_registry_and_keeps_their_name() {
    let home = home();
    let me = home.alice().await;
    let away = neighbour(&home.sanctum, 1).await;
    let account = "neighbour-1.dir.test".to_owned();
    home.directory.names(&account, "one");
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), [alice().identifier]);
    assert_eq!(home.name_of(&me, away).await, None);

    // They come: the home follows them, and asks.
    comes(&home.sanctum, away).await;
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), std::slice::from_ref(&account));
    assert_eq!(home.name_of(&me, away).await.as_deref(), Some("one"));

    // Gone again, their name stays as it was read, however old it is.
    testing::goes(&home.sanctum, away).await;
    home.directory.unnames(&account);
    home.clock.advance_ms(3 * DAY_MS);
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), [alice().identifier]);
    assert_eq!(home.name_of(&me, away).await.as_deref(), Some("one"));
}

/// Each of what the home follows an account for has it read, and its name with it,
/// and nothing else has either.
#[tokio::test(start_paused = true)]
async fn whoever_is_followed_for_any_reason_is_asked_of_by_name_and_by_log() {
    let home = home_in_a_file();
    let (folder, _) = home.file.as_ref().unwrap();
    let late = i64::MAX;
    let reasons = [
        "UPDATE sanctum_people SET paused = 1 WHERE person_id = :p".to_owned(),
        format!("INSERT INTO sanctum_sessions (session_id, token_hash, person_id, address, signing_kid, ingress, opened_at, expires_at, ended) VALUES ('s', 's', :p, 'a', 'k', 'loopback', 1, {late}, 0)"),
        "INSERT INTO sanctum_devices (device_kid, person_id, name, state, at) VALUES ('d', :p, 'n', 'admitted', 1)".to_owned(),
        "INSERT INTO sanctum_standings (standing_id, athanor_id, kind, state, security_rev, made_at) VALUES ('st', :a, 'feed', 'active', 1, 1)".to_owned(),
        "INSERT INTO sanctum_shares (share_id, athanor_id, entry_id, audience_kind, state, made_at) VALUES ('sh', :a, 'e', 'everyone', 'live', 1)".to_owned(),
        format!("INSERT INTO sanctum_door (door_id, kind, expires_at, by_person, at) VALUES ('i', 'invitation', {late}, :p, 1)"),
        "UPDATE sanctum_people SET administrator = 1 WHERE person_id = :p; INSERT INTO sanctum_vault_entries (entry_id, athanor_id, name, kind, destination, disclosable, preferred, state, revision, entered) VALUES ('v', :a, 'c', 'oauth_client', '{}', 0, 0, 'live', 1, 1)".to_owned(),
        // Nobody follows an administrator for that alone.
        "UPDATE sanctum_people SET administrator = 1 WHERE person_id = :p".to_owned(),
    ];
    let mut followed = Vec::new();
    for (number, reason) in (1..).zip(&reasons) {
        let person = neighbour(&home.sanctum, number).await;
        let athanor = testing::athanor_of(person);
        let sql = reason
            .replace(":p", &format!("'{person}'"))
            .replace(":a", &format!("'{athanor}'"));
        arca::testkit::by_hand(&folder.0, &sql);
        let account = format!("neighbour-{number}.dir.test");
        home.directory.serve(&account, alice().log.clone());
        followed.push(account);
    }
    followed.pop();
    reads_names(&home.sanctum).await;
    let sorted = |mut all: Vec<String>| {
        all.sort();
        all.dedup();
        all
    };
    assert_eq!(sorted(home.directory.named()), followed);
    home.directory.asked();
    testing::follow_all(&home.sanctum).await;
    assert_eq!(sorted(home.directory.asked()), followed);
}

#[tokio::test(start_paused = true)]
async fn nobody_who_left_while_another_was_asked_of_is_told_to_the_registry() {
    let home = home();
    home.alice().await;
    let stays = here(&home, 1).await;
    let leaves = here(&home, 2).await;
    // Whoever leaves is the last to be asked of.
    assert!(stays < leaves);
    let on_its_way = home.directory.slow();
    let sanctum = home.sanctum.clone();
    let looking = tokio::spawn(async move { reads_names(&sanctum).await });
    let mut asked = Vec::new();
    // Time goes on meanwhile: the looking waits its second since the last.
    while asked.is_empty() {
        tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        asked = home.directory.named();
    }
    testing::deny(&home.sanctum, leaves).await;
    on_its_way.cancel();
    looking.await.unwrap();
    asked.extend(home.directory.named());
    asked.sort();
    let mut still_here = ["neighbour-1.dir.test".to_owned(), alice().identifier];
    still_here.sort();
    assert_eq!(asked, still_here);
}

#[tokio::test(start_paused = true)]
async fn a_looking_asks_for_a_hundred_names_and_any_two_are_a_second_apart() {
    let home = home();
    home.alice().await;
    for number in 1..=101 {
        here(&home, number).await;
    }
    reads_names(&home.sanctum).await;
    let first = home.directory.named_at();
    // Whoever came in and whoever is due are one list.
    assert_eq!(first.len(), 100);
    reads_names(&home.sanctum).await;
    let rest = home.directory.named_at();
    assert_eq!(rest.len(), 2);
    let mut whose: Vec<_> = first
        .iter()
        .chain(&rest)
        .map(|(account, _)| account)
        .collect();
    whose.sort();
    whose.dedup();
    assert_eq!(whose.len(), 102);
    // Also from one looking to the next.
    let at: Vec<_> = first.iter().chain(&rest).map(|(_, at)| *at).collect();
    let second = std::time::Duration::from_secs(1);
    assert!(at.windows(2).all(|two| two[1] - two[0] >= second));
}

#[tokio::test(start_paused = true)]
async fn whoever_is_let_in_by_a_device_is_asked_of_as_whoever_signs_in_is() {
    let home = home();
    let account = alice().identifier;
    let me = home.alice().await;
    reads_names(&home.sanctum).await;
    home.directory.names(&account, "alice");
    home.directory.named();
    home.lets_device_in(&alice()).await;
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), [account]);
    let named = home.name_of(&me, person_of(&me)).await;
    assert_eq!(named.as_deref(), Some("alice"));
}

#[tokio::test(start_paused = true)]
async fn whoever_cannot_be_seated_is_not_listed_and_not_asked_of() {
    let home = home();
    let me = home.alice().await;
    let away = here(&home, 1).await;
    home.directory.names("neighbour-1.dir.test", "one");
    reads_names(&home.sanctum).await;
    assert_eq!(home.name_of(&me, away).await.as_deref(), Some("one"));

    // The home lets them in still, and their athanor is put away: nobody
    // seats them, so nobody is told of them.
    testing::archive(&home.sanctum, away).await;
    let thread = home.makes(&me, "Studio").await;
    let nobody = (
        Class::NotFound,
        "person_not_found".to_owned(),
        Stage::Handler,
    );
    let seats = raw(json!({ "thread": thread, "person": away }));
    assert_eq!(why(home.thread(&me, "add", seats).await), nobody);
    let everyone = home.everyone(&me).await;
    assert_eq!(everyone, listed(vec![(person_of(&me), None)]));
    home.clock.advance_ms(DAY_MS);
    home.directory.named();
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), [alice().identifier]);
}

#[tokio::test(start_paused = true)]
async fn whoever_unlocks_by_their_device_without_a_name_is_asked_of_at_once() {
    let home = home();
    let me = home.alice().await;
    let account = alice();
    let device = sessions::device_of(&home.lets_device_in(&account).await);
    reads_names(&home.sanctum).await;
    home.directory.names(&account.identifier, "alice");
    home.directory.named();
    home.unlocks(&device, &account).await;
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), [account.identifier]);
    let named = home.name_of(&me, person_of(&me)).await;
    assert_eq!(named.as_deref(), Some("alice"));
}

#[tokio::test(start_paused = true)]
async fn nobody_learns_an_account_by_the_ids_they_are_told() {
    let home = home();
    home.alice().await;
    let one = here(&home, 1).await;
    here(&home, 2).await;
    let caller = by_device(one);
    for other in home.everyone(&caller).await {
        if other["person"] != json!(one) {
            let pairs = raw(json!({ "person": other["person"] }));
            answer(home.thread(&caller, "pair", pairs).await);
        }
    }
    let listed = answer(home.thread(&caller, "list", raw(json!({}))).await);
    let listed = listed["threads"]["threads"].as_array().unwrap();
    assert_eq!(listed.len(), 2);
    for sat in listed {
        // Whom a pair is with is their id, and nothing else of them.
        assert_eq!(sat["others"].as_array().map(Vec::len), Some(1), "{sat}");
        let people = raw(json!({ "thread": sat["thread"] }));
        let there = answer(home.thread(&caller, "people", people).await).to_string();
        assert!(!there.contains("account") && !there.contains("dir.test"));
        assert!(!sat.to_string().contains("dir.test"));
    }
}

#[tokio::test(start_paused = true)]
async fn whoever_goes_before_they_are_answered_of_is_asked_of_no_more_and_keeps_what_was_read() {
    let home = home();
    let account = alice().identifier;
    let me = home.alice().await;
    let a = person_of(&me);
    let stays = here(&home, 1).await;
    home.directory.names(&account, "alice");
    reads_names(&home.sanctum).await;
    home.clock.advance_ms(DAY_MS);
    home.directory.named();

    // She comes in, the registry does not answer of her, and she goes.
    home.alice().await;
    home.directory.reachable(false);
    reads_names(&home.sanctum).await;
    assert!(home.directory.named().contains(&account));
    testing::goes(&home.sanctum, a).await;
    home.directory.reachable(true);
    for _ in 0..2 {
        home.clock.advance_ms(DAY_MS);
        reads_names(&home.sanctum).await;
        assert_eq!(home.directory.named(), ["neighbour-1.dir.test".to_owned()]);
    }
    let named = home.name_of(&by_device(stays), a).await;
    assert_eq!(named.as_deref(), Some("alice"));

    // Whoever goes while another is asked of is not asked of either.
    here(&home, 2).await;
    home.clock.advance_ms(DAY_MS);
    let on_its_way = home.directory.slow();
    let sanctum = home.sanctum.clone();
    let looking = tokio::spawn(async move { reads_names(&sanctum).await });
    let mut asked = Vec::new();
    // Time goes on meanwhile: the looking waits its second since the last.
    while asked.is_empty() {
        tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        asked = home.directory.named();
    }
    // The one that was never asked of comes first, and the other after.
    assert_eq!(asked, ["neighbour-2.dir.test".to_owned()]);
    testing::goes(&home.sanctum, stays).await;
    on_its_way.cancel();
    looking.await.unwrap();
    assert!(home.directory.named().is_empty());
}

#[tokio::test(start_paused = true)]
async fn three_accounts_that_are_never_answered_of_hold_up_nobody_behind_them() {
    let home = home();
    let me = home.alice().await;
    reads_names(&home.sanctum).await;
    let mut people = Vec::new();
    for number in 1..=4 {
        people.push(here(&home, number).await);
        let account = format!("neighbour-{number}.dir.test");
        match number {
            4 => home.directory.names(&account, "four"),
            _ => home.directory.never_answers_of(&account),
        }
    }
    home.directory.named();
    // The first three are tried, and the looking ends before the fourth.
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named().len(), 3);
    assert_eq!(home.name_of(&me, people[3]).await, None);
    // The next begins with whoever was not tried.
    reads_names(&home.sanctum).await;
    let asked = home.directory.named();
    assert_eq!(
        asked.first().map(String::as_str),
        Some("neighbour-4.dir.test")
    );
    assert_eq!(home.name_of(&me, people[3]).await.as_deref(), Some("four"));
}

#[tokio::test(start_paused = true)]
async fn an_answer_that_is_none_leaves_whoever_came_in_to_be_asked_of_again() {
    let home = home();
    let account = alice().identifier;
    let me = home.alice().await;
    let a = person_of(&me);
    reads_names(&home.sanctum).await;
    assert_eq!(home.name_of(&me, a).await, None);

    // She took a name and comes in, and the registry answers what is none.
    home.directory
        .answers_of_name(&account, b"not JSON".to_vec());
    home.alice().await;
    home.directory.named();
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), std::slice::from_ref(&account));
    assert_eq!(home.name_of(&me, a).await, None);
    // It is asked again the next time, long before the day is over.
    home.directory.names(&account, "alice");
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), std::slice::from_ref(&account));
    assert_eq!(home.name_of(&me, a).await.as_deref(), Some("alice"));

    // Three such answers in a row are a registry that does not answer.
    for number in 1..=4 {
        here(&home, number).await;
        let account = format!("neighbour-{number}.dir.test");
        home.directory.answers_of_name(&account, b"{}".to_vec());
    }
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named().len(), 3);
}

/// How the card that `me` signs for `op` on `account` says whom it is on.
async fn whom(home: &Home, me: &Caller, op: &str, account: &str) -> String {
    let args = raw(json!({ "account": account }));
    let card = asked(home.asks(me, op, args).await);
    let facts = home.card(me, card).await.facts;
    let mut whom = facts.into_iter().filter(|fact| fact.label == "Account");
    whom.next().unwrap().value
}

/// What an administrator signs for about somebody says whom by the name they
/// see on the page, whether or not the home lets them in. The account says it
/// where there is no name, and beside one that two of them had.
#[tokio::test(start_paused = true)]
async fn a_card_about_somebody_names_them() {
    const PROMOTE: &str = "door.promote";
    const ERASE: &str = "athanor.erase";
    let known = Directory::holding(&[&alice(), &bob(), &testing::carol()]);
    let home = home_with(None, known, &[]);
    let me = home.alice().await;
    for account in [bob(), testing::carol()] {
        let (_, code) = invites(&home, &me).await;
        let people = home.sanctum.people();
        let code = Secret::new(code);
        let joined = people.join(signed(&home, &account).await, &code).await;
        joined.unwrap();
    }
    let [his, hers] = [bob(), testing::carol()].map(|it| it.identifier);
    home.directory.names(&his, "bob");
    reads_names(&home.sanctum).await;
    assert_eq!(whom(&home, &me, PROMOTE, &his).await, "@bob");
    assert_eq!(whom(&home, &me, PROMOTE, &hers).await, hers);
    let out = raw(json!({ "account": his }));
    answer(home.asks(&me, "door.deny", out).await);
    assert_eq!(whom(&home, &me, ERASE, &his).await, "@bob");

    // She has the name he let go of by now.
    home.directory.names(&hers, "bob");
    home.clock.advance_ms(DAY_MS);
    let me = home.alice().await;
    reads_names(&home.sanctum).await;
    for (op, account) in [(PROMOTE, &hers), (ERASE, &his)] {
        let says = whom(&home, &me, op, account).await;
        assert_eq!(says, format!("@bob ({account})"));
    }
}
