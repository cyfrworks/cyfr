// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A chat of each platform: what it is paired with, and what its platform
//! posts to a home.

use std::collections::HashMap;
use std::net::IpAddr;

use prima::chat::{Base, Credential, Need};
use prima::dest::{HostPattern, Method};
use prima::placement::Placement;
use prima::teller::CredentialKind;
use sanctum::ops::ChannelUpdate;
use sanctum::{Channels, Chats, Client, MacScheme, Posted, PresentedMac, VaultEntry};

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

/// Where in a request `platform` reads a token.
fn read_at(platform: Platform) -> Placement {
    Placement::declared(match platform {
        Platform::Telegram => "/bot{}",
        Platform::Discord => "socket /d/token + authorization: Bot {}",
        Platform::Slack | Platform::WhatsApp => "authorization: Bearer {}",
    })
}

/// A token of `platform`'s that may be sent to `destination`.
fn token_of(platform: Platform, entry: &str, destination: Value) -> VaultEntry {
    VaultEntry {
        destination: serde_json::from_value(destination).unwrap(),
        placement: Some(read_at(platform)),
        ..lendable(entry, entry, 1)
    }
}

impl Home {
    /// Alice, with every credential any platform takes.
    async fn with_every_token(&self) -> Caller {
        let me = self.alice().await;
        for (entry, name, kind) in [
            (BOT, "telegram-studio", CredentialKind::Chat),
            (OPENER, "slack-app", CredentialKind::Chat),
            (SIGNER, "meta-secret", CredentialKind::Signing),
        ] {
            let sealed = if entry == OPENER {
                VaultEntry {
                    name: name.to_owned(),
                    ..token_of(
                        Platform::Slack,
                        entry,
                        going_to("slack.com", "POST", "/api"),
                    )
                }
            } else {
                lendable(name, entry, 1)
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

/// Where each platform's bridge sends a chat's tokens, as the bridges say it.
fn chats() -> Chats {
    let base = |at: &str| Base::parse(format!("https://{at}/")).unwrap();
    let post = |at: &str, path: Option<&str>| base(at).takes(Method::Post, path);
    let mut gateway = base("gateway.discord.gg").takes(Method::Get, Some(""));
    let below = HostPattern::parse("*.discord.gg").unwrap();
    gateway.hosts.push(below);
    let (bot, opener) = (Credential::Bot, Credential::Opener);
    let slack = |method| post("slack.com", Some(method));
    let discord = post("discord.com", Some("api/v10"));
    let whatsapp = post("graph.facebook.com:8443", Some("v27.0"));
    [
        (
            Platform::Telegram,
            vec![(bot, post("api.telegram.org", None))],
        ),
        (
            Platform::Slack,
            vec![
                (bot, slack("api/chat.postMessage")),
                (opener, slack("api/apps.connections.open")),
            ],
        ),
        (Platform::Discord, vec![(bot, discord), (bot, gateway)]),
        (Platform::WhatsApp, vec![(bot, whatsapp)]),
    ]
    .map(|(platform, needs)| {
        let placement = read_at(platform);
        let needs = needs.into_iter().map(|(with, to)| Need {
            with,
            to,
            placement: placement.clone(),
        });
        (platform, needs.collect())
    })
    .into()
}

/// What a credential may be sent to, by its hosts, its methods and its paths.
fn sent_to(hosts: &[&str], methods: &[&str], paths: &[&str]) -> Value {
    json!({
        "hosts": hosts, "scheme": "https", "port": 443, "methods": methods, "paths": paths,
    })
}

/// A credential that a chat is paired with, and what is wrong with it.
struct Misbound {
    platform: Platform,
    /// Which of the arguments it is.
    named: &'static str,
    to: Value,
    /// What its person is told is lacking.
    says: &'static [&'static str],
}

fn misbound() -> Vec<Misbound> {
    let of = |platform, named, to, says| Misbound {
        platform,
        named,
        to,
        says,
    };
    let telegram = |hosts, methods, paths, says| {
        let to = sent_to(hosts, methods, paths);
        of(Platform::Telegram, "bot", to, says)
    };
    let slack = |named, hosts, methods, paths, says| {
        let to = sent_to(hosts, methods, paths);
        of(Platform::Slack, named, to, says)
    };
    let discord = |hosts, methods, paths, says| {
        let to = sent_to(hosts, methods, paths);
        of(Platform::Discord, "bot", to, says)
    };
    let mut plain = sent_to(&["slack.com"], &["POST"], &[]);
    plain["scheme"] = "http".into();
    vec![
        telegram(&["api.example.com"], &["POST"], &[], &["api.telegram.org"]),
        telegram(&["api.telegram.org"], &["GET"], &[], &["POST"]),
        // The token is in the path, so no path of its own is one of the
        // bot's.
        telegram(&["api.telegram.org"], &["POST"], &["/bot"], &["any path"]),
        slack("bot", &["api.example.com"], &["POST"], &[], &["slack.com"]),
        slack(
            "bot",
            &["slack.com"],
            &["POST"],
            &["/api/apps.connections.open"],
            &["bot's token", "/api/chat.postMessage"],
        ),
        of(Platform::Slack, "bot", plain, &["slack.com"]),
        // Below it, and what only ends alike.
        slack(
            "opened_with",
            &["*.slack.com"],
            &["POST"],
            &[],
            &["slack.com"],
        ),
        slack(
            "opened_with",
            &["notslack.com"],
            &["POST"],
            &[],
            &["slack.com"],
        ),
        slack(
            "opened_with",
            &["slack.com"],
            &["GET"],
            &["/api"],
            &["POST"],
        ),
        slack(
            "opened_with",
            &["slack.com"],
            &["POST"],
            &["/api/chat.postMessage"],
            &["token to connect with", "/api/apps.connections.open"],
        ),
        discord(
            &["gateway.discord.gg", "*.discord.gg"],
            &["GET", "POST"],
            &[],
            &["POST", "to discord.com at"],
        ),
        // It would be paired, and lose what is written whenever its socket
        // ends.
        discord(
            &["discord.com", "gateway.discord.gg"],
            &["GET", "POST"],
            &[],
            &["GET", "to *.discord.gg at"],
        ),
        discord(
            &["discord.com", "*.discord.gg"],
            &["POST"],
            &[],
            &["GET", "gateway.discord.gg and *.discord.gg"],
        ),
        discord(
            &["discord.com", "*.discord.gg"],
            &["GET", "POST"],
            &["/api"],
            &["GET", "the path /,"],
        ),
        // Which channel it speaks in is not known before it is paired, and no
        // one of them is the others.
        discord(
            &["discord.com", "*.discord.gg"],
            &["GET", "POST"],
            &["/api/v10/channels/0/messages"],
            &["POST", "to discord.com at the path /api/v10,"],
        ),
        of(
            Platform::WhatsApp,
            "bot",
            sent_to(&["graph.facebook.com"], &["POST"], &[]),
            &["graph.facebook.com:8443", "the path /v27.0,"],
        ),
        // And so for the number it writes from.
        of(
            Platform::WhatsApp,
            "bot",
            whatsapp(&["/v27.0/0/messages"]),
            &["graph.facebook.com:8443", "the path /v27.0,"],
        ),
    ]
}

/// What a token of WhatsApp's may be sent to, where its API is another's.
fn whatsapp(paths: &[&str]) -> Value {
    let mut to = sent_to(&["graph.facebook.com"], &["POST"], paths);
    to["port"] = 8443.into();
    to
}

/// Those that may go everywhere the platform's bridge sends them.
fn bound(platform: Platform) -> [Value; 2] {
    let bot = match platform {
        Platform::Telegram => sent_to(&["api.telegram.org"], &["POST"], &[]),
        Platform::Slack => sent_to(&["slack.com"], &["POST"], &["/api"]),
        // The one below covers the gateway too.
        Platform::Discord => sent_to(&["discord.com", "*.discord.gg"], &["GET", "POST"], &[]),
        Platform::WhatsApp => whatsapp(&["/v27.0"]),
    };
    [bot, sent_to(&["slack.com"], &["POST"], &["/api"])]
}

impl Home {
    /// Alice, with a credential for each thing `platform` takes, each bound
    /// as it has to be: they are of the entries `pairing` names.
    async fn bound_for(&self, platform: Platform) -> Caller {
        let me = self.alice().await;
        let [bot, open] = bound(platform);
        let chat = CredentialKind::Chat;
        for (entry, kind, to) in [
            (BOT, chat, bot),
            (OPENER, chat, open),
            // What a platform signs with goes nowhere, wherever it may.
            (
                SIGNER,
                CredentialKind::Signing,
                sent_to(&["nowhere.example"], &["GET"], &[]),
            ),
        ] {
            let kept = token_of(platform, entry, to);
            testing::store(&self.sanctum, person_of(&me), kind, kept).await;
        }
        me
    }
}

/// Whoever pairs a chat is told what its credential lacks before they are
/// asked to sign for it. It would be paired otherwise, and never carried.
#[tokio::test]
async fn a_chat_is_paired_by_a_credential_that_may_go_where_its_bridge_sends_it() {
    for platform in Platform::ALL {
        let home = home_that_carries(chats());
        let me = home.bound_for(platform).await;
        let paired = home.asks_to_pair(&me, platform).await;
        let carried: Vec<_> = home.carried().await.into_iter().map(|it| it.0).collect();
        assert_eq!(carried, [paired.channel], "{platform:?}");
    }
    // The Gateway is at the root of its own name, so that a path of the API's
    // goes with that one.
    for (platform, to) in [
        (Platform::WhatsApp, whatsapp(&[])),
        (
            Platform::Discord,
            sent_to(
                &["discord.com", "*.discord.gg"],
                &["GET", "POST"],
                &["/api/v10", "/"],
            ),
        ),
    ] {
        let home = home_that_carries(chats());
        let me = home.bound_for(platform).await;
        let entry = EntryId::mint(1, [77; 10]).to_string();
        let kept = token_of(platform, &entry, to);
        testing::store(&home.sanctum, person_of(&me), CredentialKind::Chat, kept).await;
        let mut args = pairing(platform);
        args["bot"] = entry.into();
        // It is asked to sign for it, and nothing is lacking.
        asked(home.pair(&me, raw(args)).await);
    }
    for (nth, misbound) in misbound().into_iter().enumerate() {
        let Misbound {
            platform,
            named,
            to,
            says,
        } = misbound;
        let home = home_that_carries(chats());
        let me = home.bound_for(platform).await;
        let entry = EntryId::mint(1, [u8::try_from(nth).unwrap(); 10]).to_string();
        let kept = token_of(platform, &entry, to.clone());
        testing::store(&home.sanctum, person_of(&me), CredentialKind::Chat, kept).await;
        let mut args = pairing(platform);
        args[named] = entry.into();
        let Err(rejected) = home.pair(&me, raw(args)).await else {
            panic!("{platform:?} is paired by {to}")
        };
        let refusal = rejected.refusal();
        let reason = match named {
            "bot" => "bot_destination_mismatch",
            _ => "opener_destination_mismatch",
        };
        assert_eq!(
            (refusal.class, refusal.reason.as_str(), refusal.stage),
            (Class::InvalidArgument, reason, Stage::Fresh),
            "{to}"
        );
        let begins = format!("{} needs the ", platform.name());
        let told = &*refusal.message;
        assert!(told.starts_with(&begins), "{told}");
        assert!(
            told.ends_with("replace the token, and allow it then."),
            "{told}"
        );
        for part in says {
            assert!(told.contains(part), "{to}: {told}");
        }
        assert!(home.waiting(&me).await.is_empty());
        assert_eq!(home.carried().await, []);
    }
}

/// Whoever pairs a chat with a token that goes elsewhere in a request than
/// its platform reads it is told where that is, and signs for nothing. The
/// token would be there for somebody else to read.
#[tokio::test]
async fn a_chat_is_paired_by_no_token_that_goes_elsewhere_in_a_request() {
    for (platform, named, other) in [
        (Platform::Telegram, "bot", "authorization: Bearer {}"),
        (Platform::Discord, "bot", "authorization: Bearer {}"),
        (Platform::Slack, "bot", "x-slack-user: {}"),
        (Platform::Slack, "opened_with", "?token={}"),
        (Platform::WhatsApp, "bot", "/bot{}"),
    ] {
        let home = home_that_carries(chats());
        let me = home.bound_for(platform).await;
        let [bot, open] = bound(platform);
        let entry = EntryId::mint(1, [77; 10]).to_string();
        let to = if named == "bot" { bot } else { open };
        let kept = VaultEntry {
            placement: Some(Placement::declared(other)),
            ..token_of(platform, &entry, to)
        };
        testing::store(&home.sanctum, person_of(&me), CredentialKind::Chat, kept).await;
        let mut args = pairing(platform);
        args[named] = entry.into();
        let Err(rejected) = home.pair(&me, raw(args)).await else {
            panic!("{platform:?} is paired by a token that goes in {other}")
        };
        let refusal = rejected.refusal();
        assert_eq!(refusal.stage, Stage::Fresh);
        let needs = format!("sent as {} by ", read_at(platform));
        assert!(refusal.message.contains(&needs), "{}", refusal.message);
        assert!(home.waiting(&me).await.is_empty());
        assert_eq!(home.carried().await, []);
    }
}

/// Its person has it go to less between signing for the pairing and that.
#[tokio::test]
async fn a_credential_that_was_narrowed_since_it_was_signed_for_pairs_nothing() {
    for (platform, narrowed, to, reason) in [
        (
            Platform::Discord,
            BOT,
            sent_to(&["discord.com"], &["POST"], &[]),
            "bot_destination_mismatch",
        ),
        (
            Platform::Slack,
            OPENER,
            going_to("slack.com", "POST", "/api/chat.postMessage"),
            "opener_destination_mismatch",
        ),
    ] {
        let home = home_that_carries(chats());
        let me = home.bound_for(platform).await;
        let card = asked(home.pair(&me, raw(pairing(platform))).await);
        answer(home.signs(&me, &alice(), card).await);
        home.seals();
        let args = json!({ "entry": narrowed, "destination": to });
        answer(home.update(&me, args).await);
        let refused = why(home.pair(&me, with(card, pairing(platform))).await);
        let elsewhere = at(Class::InvalidArgument, reason, Stage::Handler);
        assert_eq!(refused, elsewhere, "{platform:?}");
        assert_eq!(home.carried().await, []);
    }
}

#[tokio::test]
async fn a_chat_app_the_home_has_no_bridge_to_is_paired_with_nobody() {
    for platform in Platform::ALL {
        let mut chats = chats();
        chats.remove(&platform);
        let home = home_that_carries(chats);
        let me = home.bound_for(platform).await;
        assert_eq!(
            why(home.pair(&me, raw(pairing(platform))).await),
            at(Class::InvalidArgument, "chat_app_not_carried", Stage::Fresh),
            "{platform:?}"
        );
        assert!(home.waiting(&me).await.is_empty());
    }
}

/// What its person signs names the app, the bot and what goes with it: each
/// credential by the name they gave it with its id after, and the bot once.
#[tokio::test]
async fn a_pairing_is_signed_for_with_everything_it_uses_shown() {
    let home = home();
    let me = home.with_every_token().await;
    for (platform, beside) in [
        (Platform::Telegram, None),
        (
            Platform::Slack,
            Some(("Connects with", format!("“slack-app” ({OPENER})"))),
        ),
        (Platform::Discord, None),
        (
            Platform::WhatsApp,
            Some(("Signed with", format!("“meta-secret” ({SIGNER})"))),
        ),
    ] {
        let card = asked(home.pair(&me, raw(pairing(platform))).await);
        let shown = home.card(&me, card).await;
        let sentence = shown.sentence.unwrap();
        let reads = format!("{} can read every message", platform.name());
        assert!(sentence.contains(&reads), "{sentence}");
        let bot = format!("“telegram-studio” ({BOT})");
        let mut expected = vec![("Bot", &*bot), ("Chat app", platform.name())];
        expected.extend(beside.as_ref().map(|(label, named)| (*label, &**named)));
        expected.sort_unstable();
        // Nothing else: what the change is on is the bot, which is said.
        let mut facts: Vec<_> = shown
            .facts
            .iter()
            .map(|it| (&*it.label, &*it.value))
            .collect();
        facts.sort_unstable();
        assert_eq!(facts, expected, "{platform:?}");
    }
}

/// Only what the catalog calls a credential is shown by the name of one. A name
/// somebody gives is what they wrote, though it reads like a credential's id.
#[tokio::test]
async fn a_name_that_reads_like_a_credentials_id_is_shown_as_it_was_written() {
    let home = home();
    let me = home.with_every_token().await;
    let facts = async |card| {
        let shown = home.card(&me, card).await.facts.into_iter();
        shown
            .map(|it| (it.label, it.value))
            .collect::<Vec<(String, String)>>()
    };
    let card = asked(home.creates(&me, raw(json!({ "label": BOT }))).await);
    assert_eq!(facts(card).await, [("Name".to_owned(), BOT.to_owned())]);
    let card = asked(home.put(&me, raw(a_key(BOT, "api_key", KEY, 1))).await);
    let shown = facts(card).await;
    let named = ("Name".to_owned(), BOT.to_owned());
    assert!(shown.contains(&named), "{shown:?}");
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

/// Its person may store another token in the place of one a chat is paired
/// with, and an older one says no place at all. Neither goes out by a chat
/// whose bridge has it go elsewhere, to open it or to write in it, and the
/// list says why that chat is silent. One that goes the same way does.
#[tokio::test]
async fn a_paired_chat_goes_by_no_token_that_came_to_go_elsewhere() {
    for platform in [
        Platform::Telegram,
        Platform::Slack,
        Platform::Discord,
        Platform::WhatsApp,
    ] {
        let home = home_that_carries(chats());
        let me = home.bound_for(platform).await;
        let asked = home.asks_to_pair(&me, platform).await;
        let paired = asked.channel;
        let code = Written {
            platform,
            ..written("1")
        };
        home.redeems_in(&code, &asked.code).await.unwrap();
        let stands = async || {
            let listed = answer(home.chats(&me).await)["channels"]["channels"].take();
            (listed[0]["state"].clone(), listed[0]["reason"].clone())
        };
        let cards = home.sanctum.cards();
        for (entry, is_opener) in [(BOT, false), (OPENER, true)] {
            if is_opener && platform != Platform::Slack {
                continue;
            }
            for (placement, goes) in [
                (None, false),
                (Some(Placement::declared("x-note: {}")), false),
                (Some(read_at(platform)), true),
            ] {
                let on = format!("{platform:?} {entry} {placement:?}");
                let entry = EntryId::parse(entry).unwrap();
                testing::places(&home.sanctum, entry, placement).await;
                let asked = if is_opener {
                    cards.opener(paired).await
                } else {
                    cards.channel(paired).await
                };
                let ended = Err((Class::Forbidden, "channel_ended".to_owned()));
                let expected = if goes { Ok(()) } else { ended };
                assert_eq!(asked.map(drop).map_err(refused), expected, "{on}");
                let silent = if goes {
                    Value::Null
                } else {
                    json!("token_unfit")
                };
                assert_eq!(stands().await, (json!("active"), silent), "{on}");
            }
        }
        // Replaced by one that fits, it is the token the chat was paired with,
        // and the chat goes on without another pairing.
        testing::places(&home.sanctum, EntryId::parse(BOT).unwrap(), None).await;
        assert_eq!(stands().await.1, json!("token_unfit"));
        let mut token = a_key("Bot", "chat", BOT, 2);
        token["destination"] = bound(platform)[0].take();
        token["placement"] = json!(read_at(platform).as_str());
        home.stores(&me, token).await;
        assert_eq!(stands().await, (json!("active"), Value::Null));
        assert!(cards.channel(paired).await.is_ok(), "{platform:?}");
        // One that its person ended is as silent.
        answer(home.revoke(&me, BOT).await);
        assert_eq!(stands().await, (json!("active"), json!("token_unfit")));
    }
}

/// Whoever replaces what a chat goes by is shown that chat: it goes on with a
/// token its bridge can use, and with what its platform signs with, and stops
/// with a token that goes elsewhere.
#[tokio::test]
async fn a_replaced_token_names_the_chats_that_go_by_it() {
    let on = "Webhooks and chats that keep working";
    let stops = "Webhooks and chats that stop until you set them up again";
    for (platform, kept) in [
        (Platform::Telegram, vec![(BOT, "chat")]),
        (Platform::Slack, vec![(BOT, "chat"), (OPENER, "chat")]),
        (Platform::WhatsApp, vec![(BOT, "chat"), (SIGNER, "signing")]),
    ] {
        let home = home_that_carries(chats());
        let me = home.bound_for(platform).await;
        let chat = home.asks_to_pair(&me, platform).await.channel;
        let named = Some(format!("{} chat ({chat})", platform.name()));
        let says = async |put: Value| {
            let card = asked(home.put(&me, raw(put)).await);
            let facts = home.card(&me, card).await.facts;
            [on, stops].map(|label| {
                let said = facts.iter().find(|fact| fact.label == label);
                said.map(|fact| fact.value.clone())
            })
        };
        for (entry, kind) in kept {
            let mut put = a_key("New", kind, entry, 2);
            if kind == "signing" {
                put.as_object_mut().unwrap().remove("destination");
                assert_eq!(says(put).await, [named.clone(), None], "{platform:?}");
                continue;
            }
            put["placement"] = json!(read_at(platform).as_str());
            assert_eq!(
                says(put.clone()).await,
                [None, named.clone()],
                "{platform:?}"
            );
            put["destination"] = bound(platform)[usize::from(entry == OPENER)].take();
            assert_eq!(
                says(put.clone()).await,
                [named.clone(), None],
                "{platform:?}"
            );
            put["placement"] = json!("x-note: {}");
            assert_eq!(says(put).await, [None, named.clone()], "{platform:?}");
        }
    }
}

/// A chat that goes by two tokens goes on with a new one only while the other
/// serves it: one that is silent for want of that is not said to go on, nor to
/// stop.
#[tokio::test]
async fn a_chat_that_lacks_its_other_token_is_not_said_to_go_on() {
    let home = home_that_carries(chats());
    let platform = Platform::Slack;
    let me = home.bound_for(platform).await;
    let chat = home.asks_to_pair(&me, platform).await.channel;
    for (kept, broken) in [(BOT, OPENER), (OPENER, BOT)] {
        let mut put = a_key("New", "chat", kept, 2);
        put["destination"] = bound(platform)[0].take();
        put["placement"] = json!(read_at(platform).as_str());
        let says = async || {
            let card = asked(home.put(&me, raw(put.clone())).await);
            let facts = home.card(&me, card).await.facts;
            answer(home.says(&me, card, "cancel").await);
            let named = chat.to_string();
            let of_it = facts.iter().find(|fact| fact.value.contains(&named));
            of_it.map(|fact| fact.label.clone())
        };
        let on = Some("Webhooks and chats that keep working".to_owned());
        assert_eq!(says().await, on, "{kept}");
        let broken = EntryId::parse(broken).unwrap();
        testing::places(&home.sanctum, broken, None).await;
        assert_eq!(says().await, None, "{kept}");
        testing::places(&home.sanctum, broken, Some(read_at(platform))).await;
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

/// On a disk that is nearly full a bridge is told all the same which chats it
/// carries, and a code whose time is up ends.
#[tokio::test]
async fn a_depleted_home_still_says_which_chats_there_are() {
    let home = home();
    let me = home.with_every_token().await;
    let kept = home.asks_to_pair(&me, Platform::Telegram).await;
    let paired = home.redeems_in(&written("1"), &kept.code).await;
    assert_eq!(paired.unwrap().channel, kept.channel);
    let late = home.asks_to_pair(&me, Platform::WhatsApp).await;
    home.depletes();
    let both: HashMap<_, _> = home.carried().await.into_iter().collect();
    assert_eq!(both, [(kept.channel, true), (late.channel, false)].into());
    home.clock.advance_ms(10 * MINUTE_MS);
    assert_eq!(home.carried().await, [(kept.channel, true)]);
    let ended = home.sanctum.channels().ended(vec![late.channel]).await;
    assert_eq!(ended.unwrap(), [late.channel]);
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
