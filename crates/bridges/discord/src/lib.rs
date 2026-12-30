// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Discord, by its Gateway: a socket that says what is written to the bot, for
//! as long as the bot says that it is there. What the bot says goes by the
//! API.
//!
//! The bot's token goes in the first message of a socket and in a header of
//! every request, and this crate never holds it: it says where, and the
//! gateway has it put there.
#![forbid(unsafe_code)]

mod wire;

use prima::chat::{
    Base, BridgeCx, BridgeError, BridgeRequest, Came, ChatBridge, Credential, Delivered,
    InboundSink, Need, Outbound, Platform, Pushed, RawPush, Socket, SocketRequest, Transport,
    pieces,
};
use prima::dest::{HostPattern, Method};
use prima::json::{self, Value, object};
use prima::task::BoxFuture;
use prima::teller::{Placement, Template};

use wire::{Heard, Place};

/// Where Discord's API is, and where a bot first asks for a socket.
pub const API: &str = "https://discord.com/";
pub const GATEWAY: &str = "https://gateway.discord.gg/";

/// Where the version of the API this bridge speaks is.
const REST: &str = "api/v10";
/// Where Discord has a bot come back to a session: at a name of its choosing
/// below this one.
const RESUMES_BELOW: &str = "*.discord.gg";

/// Discord turns away whoever does not say what it is.
const AGENT: &str = "DiscordBot (https://cyfr.run, 1)";

pub struct Discord {
    api: Base,
    gateway: Base,
}

/// What becomes of the bot's session once its socket has ended.
enum Then {
    /// It goes on over another.
    Resumes,
    /// It is over. A new one begins, and whatever was written between the
    /// two is not said.
    BeginsAnew,
}

impl Discord {
    /// The API at `api` and the Gateway at `gateway`, each `https`: Discord's
    /// own, or those of a server of one's own that speaks as it does.
    pub const fn new(api: Base, gateway: Base) -> Self {
        Self { api, gateway }
    }

    fn request(&self, path: &str, body: &Value) -> Result<BridgeRequest, BridgeError> {
        let template = Template::parse("Bot {}").map_err(|_| BridgeError::Malformed)?;
        let header = |name: &str, value: &str| (name.to_owned(), value.to_owned());
        Ok(BridgeRequest {
            method: Method::Post,
            url: self.api.at(&format!("{REST}/{path}")),
            headers: vec![
                header("content-type", "application/json"),
                header("user-agent", AGENT),
            ],
            body: json::write(body).into_bytes(),
            credential: Credential::Bot,
            placement: Placement::Header {
                name: "authorization".to_owned(),
                template,
            },
        })
    }

    /// Opens a socket for the session at `place`, or for a new one.
    async fn connects(
        &self,
        cx: &BridgeCx,
        place: Option<&Place>,
    ) -> Result<Box<dyn Socket>, BridgeError> {
        let own = self.gateway.as_str().strip_prefix("https:");
        let own = format!("wss:{}", own.unwrap_or_default());
        let at = place.map_or(own.as_str(), |place| &place.url);
        let message = place.map_or_else(wire::identifies, Place::resumes);
        let request = SocketRequest::WithToken {
            url: format!("{}/?v=10&encoding=json", at.trim_end_matches('/')),
            message: Template::parse(&message).map_err(|_| BridgeError::Malformed)?,
        };
        cx.open(request).await
    }

    /// Hands on what comes over `socket`, and answers what becomes of its
    /// session once that ends. `place` is where that is from there on.
    async fn hears(
        &self,
        cx: &BridgeCx,
        (mut socket, place): (Box<dyn Socket>, &mut Option<Place>),
        sink: &InboundSink,
    ) -> Result<Then, BridgeError> {
        // Whether the session goes on, and whether the last beat was heard.
        let (mut is_ready, mut is_heard) = (false, true);
        let mut last = place.as_ref().map(|place| place.seq);
        // One that ended before it was any use is no reason to ask for the
        // next at once.
        let again = |is_ready| {
            if is_ready {
                Ok(Then::Resumes)
            } else {
                Err(BridgeError::Unavailable)
            }
        };
        loop {
            let text = match socket.next().await? {
                Came::Text(text) => text,
                // Nobody answered the last one: the socket leads nowhere.
                Came::Beat if !is_heard => return again(is_ready),
                Came::Beat => {
                    is_heard = false;
                    socket.say(wire::beats(last)).await?;
                    continue;
                }
                Came::Closed(code) => match code {
                    // The token, or what the bot asks for, is refused for as
                    // long as neither is changed.
                    Some(4004 | 4010..=4014) => return Err(BridgeError::Unauthorized),
                    Some(4007 | 4009) => return Ok(Then::BeginsAnew),
                    _ => return again(is_ready),
                },
            };
            let (heard, seq) = wire::heard(&text)?;
            if let Some(seq) = seq {
                last = Some(seq);
                if let Some(place) = place {
                    place.seq = seq;
                }
            }
            match heard {
                Heard::Hello { every } => {
                    socket.beats(every);
                    socket.identifies().await?;
                }
                Heard::BeatNow => socket.say(wire::beats(last)).await?,
                Heard::Acknowledged => is_heard = true,
                Heard::Reconnect => return again(is_ready),
                Heard::NoSession { may_resume: true } => return again(is_ready),
                Heard::NoSession { may_resume: false } => return Ok(Then::BeginsAnew),
                Heard::Ready { session, url } => {
                    let seq = last.unwrap_or_default();
                    let new = Place { session, url, seq };
                    sink.keeps(new.write()).await?;
                    (*place, is_ready) = (Some(new), true);
                }
                Heard::Resumed => is_ready = true,
                Heard::Said { message, answers } => {
                    let at = place.as_ref().map(Place::write);
                    sink.take(message, at).await?;
                    if let Some(answers) = answers {
                        // Whoever pressed it waits three seconds for this,
                        // and what comes of it is said in the chat: whether
                        // Discord is told in time changes nothing. The
                        // socket is read on meanwhile, or no beat is sent.
                        let seen = object([("type", 6_u64.into())]);
                        cx.tells(self.request(answers.path(), &seen)?);
                    }
                }
                Heard::Other => {}
            }
        }
    }
}

impl ChatBridge for Discord {
    fn platform(&self) -> Platform {
        Platform::Discord
    }

    fn transport(&self) -> Transport {
        Transport::Socket
    }

    /// Every channel has a path of its own, and one stands here for them
    /// all. A socket that may not be come back to loses what was written
    /// while there was none.
    fn needs(&self) -> Vec<Need> {
        // It posts to a chat's channel, and to whatever a press is answered
        // at, neither of which is known before there is one.
        let says = self.api.takes(Method::Post, Some(REST));
        let mut opens = self.gateway.takes(Method::Get, Some(""));
        opens.hosts.extend(HostPattern::parse(RESUMES_BELOW));
        [says, opens]
            .map(|to| Need {
                with: Credential::Bot,
                to,
            })
            .into()
    }

    /// Goes on with the session there was, over one socket after another, or
    /// begins one: at most once, since Discord counts how many a bot begins
    /// and takes its token away past a thousand in a day. Whoever carries
    /// the channel knows when to begin again.
    fn run<'a>(
        &'a self,
        cx: &'a BridgeCx,
        sink: InboundSink,
    ) -> BoxFuture<'a, Result<(), BridgeError>> {
        Box::pin(async move {
            let mut place = cx.offset().and_then(Place::read);
            let mut has_begun = false;
            loop {
                if place.is_none() && std::mem::replace(&mut has_begun, true) {
                    return Err(BridgeError::Unavailable);
                }
                let socket = match self.connects(cx, place.as_ref()).await {
                    // The address it was to come back to leads nowhere, or
                    // the token is not one for it.
                    Err(BridgeError::Unavailable | BridgeError::Unauthorized)
                        if place.is_some() =>
                    {
                        place = None;
                        continue;
                    }
                    socket => socket?,
                };
                match self.hears(cx, (socket, &mut place), &sink).await? {
                    Then::Resumes => {}
                    Then::BeginsAnew => place = None,
                }
            }
        })
    }

    /// Discord posts nothing here: it says it over the socket.
    fn parse_push(&self, _raw: &RawPush) -> Result<Vec<Pushed>, BridgeError> {
        Err(BridgeError::Malformed)
    }

    /// Sends `out`, in as many messages as it takes, and answers the last,
    /// which has its buttons. Once one of them has gone, whatever stops the
    /// rest is said to have left it uncertain: the whole is not sent again.
    fn send<'a>(
        &'a self,
        cx: &'a BridgeCx,
        out: Outbound,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        Box::pin(async move {
            let path = format!("channels/{}/messages", out.chat);
            // One with nothing in it is no message.
            let mut delivered = Err(BridgeError::Refused);
            let text = wire::escaped(&out.text());
            let texts = pieces(&text, wire::MAX_MESSAGE_CHARS, |_| 1);
            for (nth, text) in texts.iter().enumerate() {
                let is_last = nth + 1 == texts.len();
                let buttons = if is_last { &out.buttons[..] } else { &[] };
                let message = self.request(&path, &wire::message(text, buttons))?;
                let sent = cx.send(message).await;
                delivered = match sent.and_then(|sent| wire::sent(&sent)) {
                    Ok(message) => Ok(Delivered { message }),
                    // The rest is not said again, or all of it would be.
                    Err(why) if delivered.is_ok() && why != BridgeError::Refused => {
                        return Err(BridgeError::Uncertain);
                    }
                    Err(why) => return Err(why),
                };
            }
            delivered
        })
    }
}

#[cfg(test)]
mod tests;
