// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a platform posts to a home: whether an address is a chat's, and
//! then what is written there.

use std::sync::Arc;

use hyper::HeaderMap;
use hyper::header::HeaderName;
use prima::chat::{ChatBridge, Platform, Pushed, RawPush, Signed, Transport};
use prima::secret::Secret;
use prima::{Class, Refusal, StandingId};
use sanctum::{Client, MacScheme, PresentedMac};

use super::bot::Bot;
use super::{Gateway, lock, may_pass};
use crate::serve::surface;
use crate::site::only;
use crate::tables::Word;

/// Said to whoever posts or asks what nothing takes, whatever is wrong with
/// it: whoever is no platform learns nothing of which chats there are.
pub(crate) const NOT_TAKEN: Refusal = surface(
    Class::Unauthenticated,
    "delivery_refused",
    "Nothing here accepts this delivery.",
);
/// Said where the same delivery is to be posted again.
const LATER: Refusal = surface(
    Class::Unavailable,
    "delivery_not_taken_yet",
    "This couldn't be accepted right now.",
);

/// For how long a platform sends again what was not taken: Meta for seven days,
/// and no other posts. It is well within what the key of a message is kept for.
const REPEATS_FOR_MS: u64 = 7 * 24 * 60 * 60 * 1_000;

/// The most a challenge spans.
const MAX_CHALLENGE_BYTES: usize = 128;

/// Which chat a request is for, as its path says it: `<platform>` and
/// `<channel_id>`.
fn named(rest: &[&str]) -> Option<(Platform, StandingId)> {
    let [platform, channel] = rest else {
        return None;
    };
    Some((Platform::of(platform)?, StandingId::parse(channel).ok()?))
}

/// What asks whether an address is a chat's: the token its platform was
/// given, and the challenge it takes for an answer.
struct Asked {
    token: Secret<String>,
    challenge: String,
}

/// What `query` asks, if it asks that and says each thing of it once. Each
/// is of characters no query escapes, so one that is escaped is another.
fn asked(query: &str) -> Option<Asked> {
    let (mut mode, mut token, mut challenge) = (None, None, None);
    let mut names = Vec::new();
    for pair in query.split('&') {
        let (name, value) = pair.split_once('=')?;
        if names.contains(&name) {
            return None;
        }
        names.push(name);
        match name {
            "hub.mode" => mode = Some(value),
            "hub.verify_token" => token = Some(value),
            "hub.challenge" => challenge = Some(value),
            _ => {}
        }
    }
    let plain = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-');
    let challenge = challenge
        .filter(|it| (1..=MAX_CHALLENGE_BYTES).contains(&it.len()) && it.bytes().all(plain))?;
    (mode? == "subscribe").then_some(())?;
    Some(Asked {
        token: Secret::new(token?.to_owned()),
        challenge: challenge.to_owned(),
    })
}

/// The signature `headers` present, where `signed` says it is.
fn presented(headers: &HeaderMap, signed: Signed) -> Option<PresentedMac> {
    let name = HeaderName::from_static(signed.header);
    let hex = only(headers, &name).ok()??.strip_prefix(signed.prefix)?;
    let digit = |b: u8| char::from(b).to_digit(16).map(|it| it as u8);
    let bytes = hex.as_bytes();
    if bytes.len() != 64 {
        return None;
    }
    let bytes = bytes
        .chunks(2)
        .map(|it| Some(digit(it[0])? << 4 | digit(it[1])?));
    bytes.collect::<Option<Vec<_>>>().map(PresentedMac::new)
}

/// What is said of a delivery whose looking at came to `why`.
fn refused(why: &Refusal) -> Refusal {
    if may_pass(why.class) {
        LATER
    } else {
        NOT_TAKEN
    }
}

impl Gateway {
    /// The bridge of a platform that posts, and how it signs that.
    fn posts(&self, platform: Platform) -> Option<(Arc<dyn ChatBridge>, Signed)> {
        let bridge = self.bridge(platform)?;
        match bridge.transport() {
            Transport::Webhook(signed) => Some((bridge.clone(), signed)),
            Transport::Poll | Transport::Socket => None,
        }
    }

    /// The challenge of `query`, for the platform that asks with the chat's
    /// own token whether the address `rest` says is that chat's. It is no
    /// message, and whoever asks is let in nowhere by it.
    pub(crate) async fn is_asked(
        &self,
        client: Client,
        rest: &[&str],
        query: &str,
    ) -> Result<String, Refusal> {
        let (platform, channel) = named(rest).ok_or(NOT_TAKEN)?;
        self.posts(platform).ok_or(NOT_TAKEN)?;
        let Asked { token, challenge } = asked(query).ok_or(NOT_TAKEN)?;
        let channels = self.home.sanctum.channels().at(client);
        let is = channels.is_address_of(platform, channel, &token).await;
        match is {
            Ok(()) => Ok(challenge),
            // Whoever asks too often is told so, and nobody else is told
            // anything.
            Err(why) if why.class == Class::RateLimited => Err(why),
            Err(why) => Err(refused(&why)),
        }
    }

    /// The signature a delivery to the address `rest` says presents, before
    /// any of its body is read.
    pub(crate) fn is_signed(
        &self,
        rest: &[&str],
        headers: &HeaderMap,
    ) -> Result<PresentedMac, Refusal> {
        let signed = named(rest).and_then(|(platform, _)| self.posts(platform));
        let (_, signed) = signed.ok_or(NOT_TAKEN)?;
        presented(headers, signed).ok_or(NOT_TAKEN)
    }

    /// Takes all of what a platform posted to the address `rest` says, or
    /// says that it is to be posted again: what of it was taken by then is
    /// taken once however often it comes. The teller has its signature
    /// checked over the very bytes that came, before one of them is read.
    pub(crate) async fn is_posted(
        &self,
        rest: &[&str],
        given: &PresentedMac,
        body: Vec<u8>,
    ) -> Result<(), Refusal> {
        let (platform, channel) = named(rest).ok_or(NOT_TAKEN)?;
        let sanctum = &self.home.sanctum;
        let verified = sanctum
            .custody()
            .verify(channel, MacScheme::HmacSha256, &body, given)
            .await
            .map_err(|why| refused(&why))?;
        let posted = sanctum.channels().posted(&verified).await;
        let posted = posted.map_err(|why| refused(&why))?;
        // Which bot it is to is the channel's own row to say.
        let (bridge, _) = self.posts(posted.platform).ok_or(NOT_TAKEN)?;
        if posted.platform != platform {
            return Err(NOT_TAKEN);
        }
        let bot = (posted.platform, posted.bot);
        let bot = lock(&self.bots).get(&bot).map(|it| it.it.clone());
        let bot = bot.ok_or(LATER)?;
        // What this bridge does not know is none the better for coming again.
        let pushed = bridge.parse_push(&RawPush { body }).unwrap_or_default();
        let (channels, now) = (sanctum.channels(), sanctum.store().now().0);
        let mut losses = Vec::new();
        for each in pushed {
            let (message, word) = match each {
                // It is none that its platform sends again by itself.
                Pushed::Said(_, at) if now > at.saturating_add(REPEATS_FOR_MS) => continue,
                Pushed::Said(message, _) => {
                    let taken = bot.takes(message, Some(&posted)).await;
                    taken.map_err(|_| LATER)?;
                    continue;
                }
                Pushed::Undelivered(message) => (message, Word::Failed),
                Pushed::Refused(message) => (message, Word::Refused),
                Pushed::Arrived(message) => (message, Word::Arrived),
            };
            match channels.takes_more_than_a_code(&posted).await {
                Ok(()) => self.hears(&bot, &message, word).await?,
                // There is nothing to do about one that arrived.
                Err(_) if word == Word::Arrived => {}
                // It may be followed by the very code the channel waits for.
                Err(_) => losses.push((message, word)),
            }
        }
        for (message, word) in losses {
            let takes = channels.takes_more_than_a_code(&posted).await;
            takes.map_err(|why| refused(&why))?;
            self.hears(&bot, &message, word).await?;
        }
        Ok(())
    }

    /// Has whichever chat of `bot` was sent `message` hear the `word` its
    /// platform says of it.
    /// Another bot's messages may have the same ids, and are none of this
    /// one's to speak of. One that is of no chat may be on its way to one
    /// still: that it is lost is to be said again.
    async fn hears(&self, bot: &Bot, message: &str, word: Word) -> Result<(), Refusal> {
        let chats: Vec<_> = {
            let chats = lock(&self.chats);
            let its = chats
                .iter()
                .filter(|(channel, _)| bot.is_read_for(**channel));
            its.map(|(_, it)| it.it.clone()).collect()
        };
        // Asked before each is looked at: what went out by then is known.
        let mut is_on_its_way = false;
        for chat in chats {
            is_on_its_way |= chat.sends();
            let known = chat.hears(message, word).await;
            if known.map_err(|_| LATER)? {
                return Ok(());
            }
        }
        if is_on_its_way && word != Word::Arrived {
            return Err(LATER);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use prima::Reason;

    use super::*;

    const REASON: Reason = Reason::new("delivery_refused");

    #[test]
    fn an_address_is_asked_about_in_one_way() {
        let whole = "hub.mode=subscribe&hub.challenge=1158201444&hub.verify_token=t0k-en_";
        let read = asked(whole).unwrap();
        assert_eq!(read.challenge, "1158201444");
        assert_eq!(read.token.expose_secret(), "t0k-en_");
        // In any order, and with what a platform may say beside.
        let other = "x=1&hub.verify_token=t&hub.challenge=a_B-9&hub.mode=subscribe";
        assert_eq!(asked(other).unwrap().challenge, "a_B-9");
        let long = |length| {
            let challenge = "1".repeat(length);
            format!("hub.mode=subscribe&hub.verify_token=t&hub.challenge={challenge}")
        };
        assert!(asked(&long(128)).is_some());
        for query in [
            "",
            "hub.mode=subscribe",
            "hub.mode=subscribe&hub.verify_token=t",
            "hub.mode=subscribe&hub.challenge=1",
            "hub.verify_token=t&hub.challenge=1",
            "hub.mode=unsubscribe&hub.verify_token=t&hub.challenge=1",
            "hub.mode=Subscribe&hub.verify_token=t&hub.challenge=1",
            "hub.mode=subscribe&hub.verify_token=t&hub.challenge=",
            "hub.mode=subscribe&hub.verify_token=t&hub.challenge=%3Cscript%3E",
            "hub.mode=subscribe&hub.verify_token=t&hub.challenge=<b>",
            "hub.mode=subscribe&hub.verify_token=t&hub.challenge=1.2",
            // Each once.
            "hub.mode=subscribe&hub.verify_token=t&hub.challenge=1&hub.challenge=1",
            "hub.mode=subscribe&hub.verify_token=a&hub.verify_token=b&hub.challenge=1",
            "hub.mode=subscribe&hub.mode=subscribe&hub.verify_token=t&hub.challenge=1",
            "hub.mode=subscribe&hub.verify_token=t&hub.challenge=1&",
            &long(129),
        ] {
            assert!(asked(query).is_none(), "{query}");
        }
    }

    #[test]
    fn a_signature_is_whole_and_presented_once() {
        let signed = Signed {
            header: "x-hub-signature-256",
            prefix: "sha256=",
        };
        let given = |values: &[&str]| {
            let mut headers = HeaderMap::new();
            for value in values {
                headers.append("x-hub-signature-256", value.parse().unwrap());
            }
            presented(&headers, signed).is_some()
        };
        let hex = "0aF9".repeat(16);
        let whole = format!("sha256={hex}");
        assert!(given(&[&whole]));
        assert!(!given(&[]) && !given(&[&whole, &whole]));
        for value in [
            hex.clone(),
            format!("sha1={hex}"),
            whole[..whole.len() - 2].to_owned(),
            format!("{whole}00"),
            format!("sha256={}", "0g".repeat(32)),
            "sha256=".to_owned(),
            String::new(),
        ] {
            assert!(!given(&[&value]), "{value}");
        }
    }

    #[test]
    fn a_path_names_a_platform_and_a_chat() {
        const CHAT: &str = "std_01a09fee-045b-770b-b745-a62792bb8798";
        assert!(named(&["whatsapp", CHAT]).is_some());
        for rest in [
            &["whatsapp", "std_1"][..],
            &["signal", CHAT],
            &["WhatsApp", CHAT],
            &["whatsapp"],
            &["whatsapp", CHAT, "x"],
        ] {
            assert!(named(rest).is_none(), "{rest:?}");
        }
    }

    #[test]
    fn whatever_is_wrong_is_said_alike_but_for_what_may_pass() {
        for (class, said) in [
            (Class::Unauthenticated, NOT_TAKEN),
            (Class::NotFound, NOT_TAKEN),
            (Class::Forbidden, NOT_TAKEN),
            (Class::Unavailable, LATER),
            (Class::Timeout, LATER),
        ] {
            assert_eq!(refused(&Refusal::new(class, REASON, "Why.")), said);
        }
    }
}
