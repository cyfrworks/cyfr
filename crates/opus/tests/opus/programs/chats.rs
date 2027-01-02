// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Programs are their person's own: they run what they were written to with
//! what is in its person's folder, and are looked after at their terminal. A
//! chat of theirs reaches their Aqua, and does nothing with any program.

use prima::Ingress;
use prima::Secret;
use sanctum::ops::{ChannelCreate, ChannelHandlers};

use super::*;

impl Home {
    /// Whoever calls with the token of a new chat of its person's.
    async fn by_a_chat(&self) -> Caller {
        let args = json!({ "label": "WeChat" });
        let makes = async |raw: RawCall| {
            let sanctum = self.sanctum.clone();
            let made = self.sanctum.gate().answer::<ChannelCreate>(
                &self.who,
                raw,
                |call| Box::pin(async move { ChannelHandlers::create(&*sanctum, call).await }),
                sanctum::unrepeatable,
            );
            Ok::<_, GateRejection>(read(made.await?.get()))
        };
        let card = makes(raw(&args)).await.unwrap_err().card().unwrap();
        signs(&self.sanctum, &self.who, card).await;
        let signed = RawCall {
            confirmation: Some(card),
            ..raw(&args)
        };
        let made = makes(signed).await.unwrap();
        let token = Secret::new(made["created"]["token"].as_str().unwrap().to_owned());
        let channels = self.sanctum.channels();
        channels.token(&token, Ingress::Loopback).await.unwrap()
    }
}

#[tokio::test]
async fn a_chat_does_nothing_with_programs() {
    let mut home = Home::live().await;
    home.backends.plays("the-shell", || echoes);
    home.signs_for(&shell(), false).await;
    let session = home.opens("shell").await.unwrap();
    let before = home.lists().await;
    let chat = home.by_a_chat().await;
    let person = std::mem::replace(&mut home.who, chat);

    let mut other = shell();
    other["program"] = "other".into();
    let mut changed = shell();
    changed.as_object_mut().unwrap().remove("way");
    changed["seen"] = 1.into();
    let refusals = [
        home.creates(&other).await.map(drop),
        home.update(raw(&changed)).await.map(drop),
        home.asks_for_them().await.map(drop),
        home.opens("shell").await.map(drop),
        home.types("shell", session, "ls").await,
        home.closes("shell", session).await,
        home.deletes_at("shell", 1).await.map(drop),
        home.watches("shell", session, None).await.map(drop),
    ];
    for (at, came) in refusals.into_iter().enumerate() {
        let no = came.expect_err("a chat is refused");
        assert_eq!(
            refused(&no),
            (Class::Forbidden, "caller_not_allowed"),
            "{at}"
        );
        assert!(no.card().is_none(), "{at}");
    }
    let running = home.backends.running();
    assert_eq!(running.len(), 1);
    assert!(home.backends.told(&running[0].0).is_empty());

    // Its person does all of it, at their browser.
    home.who = person;
    assert_eq!(home.lists().await, before);
    let mut screen = home.watches("shell", session, None).await.unwrap();
    assert_eq!(shows(&mut screen).await, "$ ");
    home.types("shell", session, "ls").await.unwrap();
    home.closes("shell", session).await.unwrap();
    home.opens("shell").await.unwrap();
    home.deletes("shell").await.unwrap();
    assert!(home.lists().await.is_empty());
}

/// A turn goes on for its person, and tells what they have.
#[tokio::test]
async fn a_turn_lists_its_person_s_programs() {
    let mut home = Home::open().await;
    home.creates(&shell()).await.unwrap();
    home.who = Caller::Turn(home.turn(1, 1));
    assert_eq!(home.lists().await[0]["program"], "shell");
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no).0, Class::NotFound);
}
