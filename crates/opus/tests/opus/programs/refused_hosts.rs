// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program asked for by name and was not let reach, as its person sees
//! it and no turn of theirs does.

use super::*;

const REFUSED: &str = "raw.githubusercontent.com";

impl Home {
    async fn refusals(&self, name: &str) -> Result<Vec<Value>, GateRejection> {
        let mut said = self.refusals_of(name).await?;
        Ok(serde_json::from_value(said["refusals"].take()).unwrap())
    }

    /// The same, with the revision of the program they are of.
    async fn refusals_of(&self, name: &str) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ProgramRefusals>(
            &self.who,
            raw(&json!({ "program": name })),
            |call| Box::pin(async move { ProgramHandlers::refusals(&*first, call).await }),
            sanctum::unrepeatable,
        );
        let mut said = read(answered.await?.get());
        Ok(said["refusals"].take())
    }

    /// The hosts alone.
    async fn refused_hosts(&self) -> Vec<Value> {
        let refusals = self.refusals("shell").await.unwrap();
        refusals.iter().map(|it| it["host"].clone()).collect()
    }
}

/// Whoever opens a session is told which definition of its program it runs, so
/// that what it is refused is known to be of that one. Asked again it is told
/// the same, until its program is another.
#[tokio::test]
async fn an_opened_session_says_which_definition_it_runs() {
    let home = Home::open().await;
    home.backends.plays("the-shell", || curls);
    home.creates(&shell()).await.unwrap();
    let opens = async || {
        let mut said = home.acts(keyed("k1", &opening("shell"))).await.unwrap();
        said["opened"].take()
    };
    let first = opens().await;
    let of = home.lists().await[0]["revision"].clone();
    assert_eq!(first["revision"], of);
    assert_eq!(home.refusals_of("shell").await.unwrap()["revision"], of);
    assert_eq!(opens().await, first);

    let mut changed = shell();
    changed.as_object_mut().unwrap().remove("way");
    changed["seen"] = of;
    changed["hosts"] = json!([REFUSED]);
    home.update(raw(&changed)).await.unwrap();
    assert_eq!(opens().await, json!({ "session": first["session"] }));
}

/// Each line that is typed is a host the shell asks for and is refused, but
/// for `exit`.
fn curls(heard: Heard<'_>) -> Vec<Does> {
    let asks = |host| vec![Does::IsRefused(host), Does::Writes(b"curl: (6)".to_vec())];
    match heard {
        Heard::Bytes(b"exit") => vec![Does::IsRefused("last.example.com"), Does::Exits(6)],
        Heard::Bytes(b"other") => asks("other.example.com"),
        Heard::Bytes(_) => asks(REFUSED),
        _ => Vec::new(),
    }
}

#[tokio::test]
async fn a_person_sees_the_hosts_their_program_was_refused() {
    let mut home = Home::open().await;
    home.backends.plays("the-shell", || curls);
    home.creates(&shell()).await.unwrap();
    assert!(home.refusals("shell").await.unwrap().is_empty());

    let session = home.opens("shell").await.unwrap();
    let mut shown = home.watches("shell", session, None).await.unwrap();
    for line in ["curl", "other", "curl"] {
        home.types("shell", session, line).await.unwrap();
        assert_eq!(shows(&mut shown).await, "curl: (6)");
    }
    // Each once, the last that is new first.
    assert_eq!(home.refused_hosts().await, ["other.example.com", REFUSED]);
    let said = &home.refusals("shell").await.unwrap()[1];
    assert_eq!(said["reason"], "not_named");
    assert!(said["at"].as_u64().unwrap() > 0);
    let listed = home.lists().await[0]["revision"].clone();
    assert_eq!(home.refusals_of("shell").await.unwrap()["revision"], listed);

    // What it asked for at its end is said of a session that is over.
    home.types("shell", session, "exit").await.unwrap_err();
    assert!(shows(&mut shown).await.starts_with("ended: "));
    let last = ["last.example.com", "other.example.com", REFUSED];
    assert_eq!(home.refused_hosts().await, last);

    // No turn is told: a name is what the program made of it.
    let turn = Caller::Turn(home.turn(1, 1));
    let me = std::mem::replace(&mut home.who, turn);
    let no = home.refusals("shell").await.unwrap_err();
    assert_eq!(refused(&no).0, Class::NotFound);
    assert!(!home.lists().await[0].to_string().contains(REFUSED));
    home.who = me;

    // A program that is changed may be let reach others: nothing was refused
    // to it as it is now.
    let mut changed = shell();
    changed.as_object_mut().unwrap().remove("way");
    changed["seen"] = json!(1);
    changed["hosts"] = json!([REFUSED]);
    home.update(raw(&changed)).await.unwrap();
    let now = home.refusals_of("shell").await.unwrap();
    assert_eq!(now["refusals"], json!([]));
    assert_ne!(now["revision"], listed);

    home.deletes("shell").await.unwrap();
    let no = home.refusals("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::NotFound, "program_not_found"));
}
