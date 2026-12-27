// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A chat of each platform: what it is paired with, and what its platform
//! posts to a home.

use std::net::IpAddr;

use prima::teller::CredentialKind;
use sanctum::ops::ChannelUpdate;
use sanctum::{Channels, Client, MacScheme, Posted, PresentedMac, VaultEntry};

use super::shares::lendable;
use super::*;

/// The token Slack is connected to with, and the secret WhatsApp signs with.
const OPENER: &str = "ent_01a09fee-045b-770b-b745-a62792bb8801";
const SIGNER: &str = "ent_01a09fee-045b-770b-b745-a62792bb8802";

/// A chat that was just asked for.
struct Asked {
    channel: StandingId,
    code: String,
    verify_token: Option<String>,
}

fn pairing(platform: Platform) -> Value {
    let mut args = json!({ "platform": platform.word(), "bot": BOT });
    match platform {
        Platform::Slack => args["opened_with"] = OPENER.into(),
        Platform::WhatsApp => args["signed_with"] = SIGNER.into(),
        Platform::Telegram | Platform::Discord => {}
    }
    args
}

fn refused(why: Refusal) -> (Class, String) {
    (why.class, why.reason.as_str().to_owned())
}

/// A message to Alice's WhatsApp number.
fn to_whatsapp(message: &str) -> Written {
    Written {
        platform: Platform::WhatsApp,
        ..written(message)
    }
}

/// `host`, for `method` and below `path`.
fn going_to(host: &str, method: &str, path: &str) -> Value {
    json!({
        "hosts": [host], "scheme": "https", "port": 443, "methods": [method], "paths": [path],
    })
}

/// A token to connect with that may be sent to `destination`.
fn opener(entry: &str, destination: Value) -> VaultEntry {
    VaultEntry {
        destination: serde_json::from_value(destination).unwrap(),
        ..lendable(entry, entry, 1)
    }
}

impl Home {
    /// Alice, with every credential any platform takes.
    async fn with_every_token(&self) -> Caller {
        let me = self.alice().await;
        for (entry, kind) in [
            (BOT, CredentialKind::Chat),
            (OPENER, CredentialKind::Chat),
            (SIGNER, CredentialKind::Signing),
        ] {
            let sealed = if entry == OPENER {
                opener(entry, going_to("slack.com", "POST", "/api"))
            } else {
                lendable(entry, entry, 1)
            };
            testing::store(&self.sanctum, person_of(&me), kind, sealed).await;
        }
        me
    }

    async fn asks_to_pair(&self, me: &Caller, platform: Platform) -> Asked {
        let args = pairing(platform);
        let card = asked(self.pair(me, raw(args.clone())).await);
        answer(self.signs(me, &alice(), card).await);
        let answered = answer(self.pair(me, with(card, args)).await);
        let unpaired = &answered["unpaired"];
        Asked {
            channel: serde_json::from_value(unpaired["channel"].clone()).unwrap(),
            code: unpaired["code"].as_str().unwrap().to_owned(),
            verify_token: unpaired["verify_token"].as_str().map(str::to_owned),
        }
    }

    /// What the home makes of a signed delivery to `channel`'s address.
    async fn is_posted(&self, channel: StandingId) -> Result<Posted, (Class, String)> {
        let given = PresentedMac::new(vec![1]);
        let custody = self.sanctum.custody();
        let verified = custody.verify(channel, MacScheme::HmacSha256, b"{}", &given);
        let verified = verified.await.map_err(refused)?;
        let posted = self.sanctum.channels().posted(&verified).await;
        posted.map_err(refused)
    }

    fn by_post(&self, posted: &Posted) -> Channels {
        self.sanctum.channels().by_post(posted)
    }

    async fn is_address_of(
        &self,
        channel: StandingId,
        platform: Platform,
        token: &str,
    ) -> Result<(), (Class, String)> {
        let token = Secret::new(token.to_owned());
        let channels = self.sanctum.channels();
        let is = channels.is_address_of(platform, channel, &token).await;
        is.map_err(refused)
    }

    async fn pauses(&self, me: &Caller, channel: StandingId, paused: bool) {
        let owner = self.sanctum.clone();
        let args = json!({ "channel": channel, "paused": paused });
        let gate = self.sanctum.gate();
        let updated = gate.answer::<ChannelUpdate>(
            me,
            raw(args),
            move |call| Box::pin(async move { ChannelHandlers::update(&*owner, call).await }),
            sanctum::unrepeatable,
        );
        answer(updated.await);
    }
}

fn unsigned<T>() -> Result<T, (Class, String)> {
    Err((Class::Unauthenticated, "signature_refused".to_owned()))
}

fn not_so() -> Result<(), (Class, String)> {
    Err((Class::Unauthenticated, "delivery_refused".to_owned()))
}

/// Each platform with every mix of the credentials there are: just one of
/// them is right. Any other pairs nothing, and nobody is asked to sign for it.
#[tokio::test]
async fn each_platform_is_paired_with_the_credentials_it_takes_and_no_other() {
    let home = home();
    let me = home.with_every_token().await;
    for platform in Platform::ALL {
        let right = pairing(platform);
        for (opener, signer) in [
            (None, None),
            (Some(OPENER), None),
            (None, Some(SIGNER)),
            (Some(OPENER), Some(SIGNER)),
        ] {
            let mut args = json!({ "platform": platform.word(), "bot": BOT });
            if let Some(opener) = opener {
                args["opened_with"] = opener.into();
            }
            if let Some(signer) = signer {
                args["signed_with"] = signer.into();
            }
            if args == right {
                continue;
            }
            let mismatch = at(
                Class::InvalidArgument,
                "channel_credentials_mismatch",
                Stage::Fresh,
            );
            let mixed = why(home.pair(&me, raw(args.clone())).await);
            assert_eq!(mixed, mismatch, "{args}");
        }
        assert!(home.waiting(&me).await.is_empty(), "{platform:?}");
        assert_eq!(home.carried().await, []);
        let paired = home.asks_to_pair(&me, platform).await;
        assert_eq!(home.carried().await, [(paired.channel, false)]);
        let says_one = platform == Platform::WhatsApp;
        assert_eq!(paired.verify_token.is_some(), says_one, "{platform:?}");
        // One is asked for at a time here.
        testing::stop(&home.sanctum, paired.channel, true).await;
    }
}

/// Beside the bot, whatever else is named is held to the same, before anyone
/// is asked to sign for it.
#[tokio::test]
async fn a_credential_beside_the_bot_is_live_its_persons_own_and_of_its_kind() {
    let home = home();
    let me = home.with_every_token().await;
    let other = testing::neighbour(&home.sanctum, 1).await;
    let [theirs, theirs_too, ended, ended_too] = [1, 2, 3, 4].map(|n| EntryId::mint(1, [n; 10]));
    for (whose, entry, kind, live) in [
        (other, theirs, CredentialKind::Chat, true),
        (other, theirs_too, CredentialKind::Signing, true),
        (person_of(&me), ended, CredentialKind::Chat, false),
        (person_of(&me), ended_too, CredentialKind::Signing, false),
    ] {
        testing::stores(&home.sanctum, whose, entry, kind, live).await;
    }
    let nothing = EntryId::mint(1, [9; 10]).to_string();
    for (platform, name, reason, wrong) in [
        (
            Platform::Slack,
            "opened_with",
            "opener_not_found",
            [&theirs.to_string(), &ended.to_string(), SIGNER, &nothing],
        ),
        (
            Platform::WhatsApp,
            "signed_with",
            "signing_credential_not_found",
            [
                &theirs_too.to_string(),
                &ended_too.to_string(),
                OPENER,
                &nothing,
            ],
        ),
    ] {
        for entry in wrong {
            let mut args = pairing(platform);
            args[name] = entry.into();
            assert_eq!(
                why(home.pair(&me, raw(args)).await),
                at(Class::NotFound, reason, Stage::Fresh),
                "{entry}"
            );
        }
    }
    assert!(home.waiting(&me).await.is_empty());
    assert_eq!(home.carried().await, []);
}

/// Slack is asked for the address of its socket at slack.com. A token that
/// may not go there would pair a chat that never hears anything.
#[tokio::test]
async fn an_opener_that_may_not_go_to_slack_pairs_nothing() {
    let home = home();
    let me = home.with_every_token().await;
    let elsewhere = |stage| at(Class::InvalidArgument, "opener_destination_mismatch", stage);
    for (n, (host, method, path)) in [
        ("api.example.com", "POST", "/api"),
        // Below it, and what only ends alike.
        ("*.slack.com", "POST", "/api"),
        ("notslack.com", "POST", "/api"),
        ("slack.com", "GET", "/api"),
        ("slack.com", "POST", "/services"),
    ]
    .into_iter()
    .enumerate()
    {
        let entry = EntryId::mint(1, [u8::try_from(n).unwrap(); 10]).to_string();
        let kept = opener(&entry, going_to(host, method, path));
        testing::store(&home.sanctum, person_of(&me), CredentialKind::Chat, kept).await;
        let mut args = pairing(Platform::Slack);
        args["opened_with"] = entry.into();
        assert_eq!(
            why(home.pair(&me, raw(args)).await),
            elsewhere(Stage::Fresh),
            "{method} {host}{path}"
        );
    }
    assert!(home.waiting(&me).await.is_empty());

    // Its person has it go to less between signing for it and the pairing.
    let card = asked(home.pair(&me, raw(pairing(Platform::Slack))).await);
    answer(home.signs(&me, &alice(), card).await);
    let narrower = going_to("slack.com", "POST", "/api/chat.postMessage");
    home.seals();
    let args = json!({ "entry": OPENER, "destination": narrower });
    answer(home.update(&me, args).await);
    let signed = with(card, pairing(Platform::Slack));
    assert_eq!(why(home.pair(&me, signed).await), elsewhere(Stage::Handler));
    assert_eq!(home.carried().await, []);
}

/// What its person signs names the app, the bot and what goes with it.
#[tokio::test]
async fn a_pairing_is_signed_for_with_everything_it_uses_shown() {
    let home = home();
    let me = home.with_every_token().await;
    for (platform, beside) in [
        (Platform::Telegram, None),
        (Platform::Slack, Some(("Connects with", OPENER))),
        (Platform::Discord, None),
        (Platform::WhatsApp, Some(("Signed with", SIGNER))),
    ] {
        let card = asked(home.pair(&me, raw(pairing(platform))).await);
        let shown = home.card(&me, card).await;
        let sentence = shown.sentence.unwrap();
        let reads = format!("{} can read every message", platform.name());
        assert!(sentence.contains(&reads), "{sentence}");
        let facts = shown.facts.iter();
        let facts: BTreeMap<_, _> = facts.map(|it| (&*it.label, &*it.value)).collect();
        assert_eq!((facts["Bot"], facts["Chat app"]), (BOT, platform.word()));
        for label in ["Connects with", "Signed with"] {
            let named = beside.filter(|(it, _)| *it == label);
            let named = named.map(|(_, entry)| entry);
            assert_eq!(facts.get(label).copied(), named, "{platform:?}");
        }
    }
}

/// Slack is connected to with one token and spoken to with another. A chat
/// that has the one has no other, and neither goes out once it has ended.
#[tokio::test]
async fn a_chat_is_connected_with_its_own_opener() {
    let home = home();
    let me = home.with_every_token().await;
    let slack = home.asks_to_pair(&me, Platform::Slack).await;
    let telegram = home.asks_to_pair(&me, Platform::Telegram).await;
    let cards = home.sanctum.cards();
    let entry = |allowed| testing::attached(&allowed).map(|entry| entry.to_string());
    let bot = cards.channel(slack.channel).await.unwrap();
    let opener = cards.opener(slack.channel).await.unwrap();
    assert_eq!(entry(bot).as_deref(), Some(BOT));
    assert_eq!(entry(opener).as_deref(), Some(OPENER));
    assert!(cards.channel(telegram.channel).await.is_ok());
    let none = cards.opener(telegram.channel).await.map(drop);
    let ended = (Class::Forbidden, "channel_ended".to_owned());
    assert_eq!(none.map_err(refused), Err(ended.clone()));
    // The person takes the token away, and later the chat.
    answer(home.revoke(&me, OPENER).await);
    assert!(cards.opener(slack.channel).await.is_err());
    assert!(cards.channel(slack.channel).await.is_ok());
    testing::stop(&home.sanctum, slack.channel, true).await;
    for asked in [
        cards.channel(slack.channel).await,
        cards.opener(slack.channel).await,
    ] {
        assert_eq!(asked.map(drop).map_err(refused), Err(ended.clone()));
    }
}

/// WhatsApp asks whether an address is the chat's with the token it was
/// given, and with nothing else. It may ask again for as long as the chat is
/// there.
#[tokio::test]
async fn an_address_is_a_chats_by_its_own_token_alone() {
    let home = home_in_a_file();
    let me = home.with_every_token().await;
    let telegram = home.asks_to_pair(&me, Platform::Telegram).await;
    let asked = home.asks_to_pair(&me, Platform::WhatsApp).await;
    let (channel, token) = (asked.channel, asked.verify_token.unwrap());
    // As much as any token of the home's, said once and kept as its hash.
    assert_eq!(token.len(), 43);
    home.sanctum
        .store()
        .read(|_| Ok::<_, Refusal>(()))
        .await
        .unwrap();
    assert!(!home.keeps(&token) && !home.keeps(&asked.code));
    let whatsapp = Platform::WhatsApp;
    assert_eq!(home.is_address_of(channel, whatsapp, &token).await, Ok(()));
    let nothing = StandingId::mint(1, [9; 10]);
    let cased = token.to_ascii_uppercase();
    for (channel, platform, token) in [
        // What the address itself says, the code and what is near the token.
        (channel, whatsapp, &*channel.to_string()),
        (channel, whatsapp, &*asked.code),
        (channel, whatsapp, &*cased),
        (channel, whatsapp, &token[..42]),
        (channel, whatsapp, ""),
        // The right one for something else.
        (channel, Platform::Telegram, &*token),
        (telegram.channel, whatsapp, &*token),
        (telegram.channel, Platform::Telegram, &*token),
        (nothing, whatsapp, &*token),
    ] {
        let is = home.is_address_of(channel, platform, token).await;
        assert_eq!(is, not_so(), "{channel} {platform:?}");
    }
    // Paired, it is the same chat, whose address it is asked about again.
    let paired = home.redeems_in(&to_whatsapp("1"), &asked.code).await;
    assert_eq!(paired.unwrap().channel, channel);
    assert_eq!(home.is_address_of(channel, whatsapp, &token).await, Ok(()));
    home.pauses(&me, channel, true).await;
    assert_eq!(
        home.is_address_of(channel, whatsapp, &token).await,
        not_so()
    );
    home.pauses(&me, channel, false).await;
    assert_eq!(home.is_address_of(channel, whatsapp, &token).await, Ok(()));
    testing::stop(&home.sanctum, channel, true).await;
    assert_eq!(
        home.is_address_of(channel, whatsapp, &token).await,
        not_so()
    );

    // One whose code came too late is nobody's.
    let late = home.asks_to_pair(&me, whatsapp).await;
    let token = late.verify_token.unwrap();
    assert_eq!(
        home.is_address_of(late.channel, whatsapp, &token).await,
        Ok(())
    );
    home.clock.advance_ms(10 * MINUTE_MS);
    let is = home.is_address_of(late.channel, whatsapp, &token).await;
    assert_eq!(is, not_so());
}

/// Whoever asks with a wrong token too often is refused before the right one
/// is looked at, and holds up nobody who asks from elsewhere.
#[tokio::test]
async fn whoever_guesses_at_an_address_is_counted() {
    let home = home();
    let me = home.with_every_token().await;
    let asked = home.asks_to_pair(&me, Platform::WhatsApp).await;
    let token = Secret::new(asked.verify_token.unwrap());
    let from = |last: u8| {
        let at = IpAddr::from([192, 0, 2, last]);
        home.sanctum.channels().at(Client::Address(at))
    };
    let wrong = Secret::new("wrong".to_owned());
    let asks = async |last, token: &Secret<String>| {
        let channels = from(last);
        let is = channels.is_address_of(Platform::WhatsApp, asked.channel, token);
        is.await.map_err(|why| why.class)
    };
    for _ in 0..20 {
        assert_eq!(asks(1, &wrong).await, Err(Class::Unauthenticated));
    }
    assert_eq!(asks(1, &wrong).await, Err(Class::RateLimited));
    assert_eq!(asks(1, &token).await, Err(Class::RateLimited));
    assert_eq!(asks(2, &token).await, Ok(()));
    home.clock.advance_ms(MINUTE_MS);
    assert_eq!(asks(1, &token).await, Ok(()));
}

/// The message that pairs a chat is signed as every other is, and is the one
/// thing taken by the address of a chat that is not paired yet.
#[tokio::test]
async fn what_is_posted_to_a_chat_that_waits_is_a_code_or_nothing() {
    let home = home();
    let me = home.with_every_token().await;
    let first = home.asks_to_pair(&me, Platform::WhatsApp).await;
    let posted = home.is_posted(first.channel).await.unwrap();
    // As the chat's own row has it. What was posted was not looked at.
    assert_eq!(posted.platform, Platform::WhatsApp);
    assert_eq!(posted.bot.to_string(), BOT);
    let channels = home.by_post(&posted);
    let writer = channels.writer(&to_whatsapp("1")).await.unwrap();
    assert!(matches!(writer, Writer::Stranger));
    let code = Secret::new(first.code.clone());
    let paired = channels.redeem(&to_whatsapp("1"), code).await.unwrap();
    assert_eq!(paired.channel, first.channel);
    // It acts now, and what its person writes is theirs.
    let writer = channels.writer(&to_whatsapp("2")).await.unwrap();
    assert!(matches!(writer, Writer::Theirs(it) if it.channel == first.channel));

    // A second chat of the same number waits, and what the first one writes
    // comes to its address: it is kept back, and is no guess at the code.
    let second = home.asks_to_pair(&me, Platform::WhatsApp).await;
    let posted = home.is_posted(second.channel).await.unwrap();
    let channels = home.by_post(&posted);
    for _ in 0..2 {
        let writer = channels.writer(&to_whatsapp("3")).await.map(drop);
        let waits = (Class::Unavailable, "channel_unpaired".to_owned());
        assert_eq!(writer.map_err(refused), Err(waits));
    }
    let beside = Written {
        chat: "chat-2".to_owned(),
        user: "user-2".to_owned(),
        ..to_whatsapp("4")
    };
    let code = Secret::new(second.code);
    let paired = channels.redeem(&beside, code).await.unwrap();
    assert_eq!(paired.channel, second.channel);
    // Then each is taken by either's address.
    for (from, channel) in [(to_whatsapp("3"), first.channel), (beside, second.channel)] {
        let writer = channels.writer(&from).await.unwrap();
        assert!(matches!(
            writer,
            Writer::Theirs(it) | Writer::TheirCode(it) if it.channel == channel
        ));
    }
}

/// A signature is looked at for a chat that acts or can still send its code,
/// and for no other: the teller is not even asked.
#[tokio::test]
async fn nothing_is_posted_to_a_chat_that_is_not_carried() {
    let home = home();
    let me = home.with_every_token().await;
    let person = person_of(&me);
    let asked = |home: &Home| home.teller.asked().len();

    let late = home.asks_to_pair(&me, Platform::WhatsApp).await;
    home.clock.advance_ms(10 * MINUTE_MS);
    let before = asked(&home);
    assert_eq!(home.is_posted(late.channel).await.map(drop), unsigned());

    // One of a platform that posts nothing has no secret to sign with.
    let telegram = home.asks_to_pair(&me, Platform::Telegram).await;
    assert_eq!(home.is_posted(telegram.channel).await.map(drop), unsigned());

    let chat = home.asks_to_pair(&me, Platform::WhatsApp).await;
    let paired = home.redeems_in(&to_whatsapp("1"), &chat.code).await;
    assert_eq!(paired.unwrap().channel, chat.channel);
    let posted = home.is_posted(chat.channel).await.unwrap();
    assert_eq!(asked(&home), before + 1);
    home.pauses(&me, chat.channel, true).await;
    assert_eq!(home.is_posted(chat.channel).await.map(drop), unsigned());
    // Nor is what was on its way taken once it is paused.
    let writer = home.by_post(&posted).writer(&to_whatsapp("2")).await;
    assert_eq!(writer.map(drop).map_err(refused), unsigned());
    let code = Secret::new("AAAAAAAAAA".to_owned());
    let redeemed = home.by_post(&posted).redeem(&to_whatsapp("2"), code).await;
    assert_eq!(redeemed.map(drop).map_err(refused), unsigned());
    home.pauses(&me, chat.channel, false).await;
    assert!(home.is_posted(chat.channel).await.is_ok());

    testing::archive(&home.sanctum, person).await;
    assert_eq!(home.is_posted(chat.channel).await.map(drop), unsigned());
    assert_eq!(asked(&home), before + 2);
}
