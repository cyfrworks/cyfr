// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What everyone of a home is called: the name their account holds at the
//! registry, as the home read it there.

use sanctum::ops::{SharedThreadEveryone, SharedThreadHandlers};
use sanctum::testing::{by_device, neighbour, reads_names};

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

    /// What `caller` is told `person` is called.
    async fn name_of(&self, caller: &Caller, person: PersonId) -> Option<String> {
        let everyone = self.everyone(caller).await;
        let found = everyone.iter().find(|one| one["person"] == json!(person));
        let name = found.expect("they are of the home").get("name");
        name.map(|name| name.as_str().unwrap().to_owned())
    }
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
    let nameless = neighbour(&home.sanctum, 1).await;
    let gone = neighbour(&home.sanctum, 2).await;

    // Nobody is called anything before the registry was asked.
    let unread = listed(vec![(a, None), (nameless, None), (gone, None)]);
    assert_eq!(home.everyone(&me).await, unread);
    reads_names(&home.sanctum).await;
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
}

#[tokio::test(start_paused = true)]
async fn a_name_stands_for_a_day_and_is_then_read_again() {
    let home = home();
    let account = alice().identifier;
    home.directory.names(&account, "alice");
    let me = home.alice().await;
    let a = person_of(&me);
    reads_names(&home.sanctum).await;
    assert_eq!(home.directory.named(), [account.clone()]);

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
    assert_eq!(home.directory.named(), [account.clone()]);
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
    assert_eq!(home.directory.named(), [account.clone()]);
    assert_eq!(home.name_of(&me, a).await.as_deref(), Some("alice"));
    home.directory.reachable(true);

    // One that answers of another account, or with what is no name.
    let of_another = format!(
        r#"{{"protocol":"cyfr-handle/v1","registry":"dir.test","handle":"mallory","identifier":"{}","directory":"https://dir.test"}}"#,
        bob().identifier
    );
    let no_name = of_another.replace(&bob().identifier, &account);
    let no_name = no_name.replace("mallory", "Not A Name");
    for answer in [of_another, no_name, "not JSON".to_owned()] {
        home.directory
            .answers_of_name(&account, answer.into_bytes());
        reads_names(&home.sanctum).await;
        // It is asked again the next time, and until then nothing changed.
        assert_eq!(home.directory.named(), [account.clone()]);
        assert_eq!(home.name_of(&me, a).await.as_deref(), Some("alice"));
    }
}

#[tokio::test(start_paused = true)]
async fn an_account_no_registry_could_name_has_no_name_and_holds_nobody_else_up() {
    let home = home();
    let account = alice().identifier;
    home.directory.names(&account, "alice");
    let me = home.alice().await;
    let a = person_of(&me);
    let [first, last] = [1, 2].map(|number| format!("neighbour-{number}.dir.test"));
    let unnamed = [
        neighbour(&home.sanctum, 1).await,
        neighbour(&home.sanctum, 2).await,
    ];
    for account in [&first, &last] {
        home.directory.cannot_name(account);
    }
    reads_names(&home.sanctum).await;
    let mut asked = home.directory.named();
    asked.sort();
    let mut all = vec![account, first, last];
    all.sort();
    assert_eq!(asked, all);
    assert_eq!(home.name_of(&me, a).await.as_deref(), Some("alice"));
    for person in unnamed {
        assert_eq!(home.name_of(&me, person).await, None);
    }
    // That they have none was read, and stands for the day.
    reads_names(&home.sanctum).await;
    assert!(home.directory.named().is_empty());
}
