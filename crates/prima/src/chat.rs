// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one shape a chat platform is spoken to in: a bridge turns its
//! platform's messages into `Inbound` and `Outbound` into its platform's.
//!
//! A bridge holds no credential and opens no connection. It says where a
//! request or a socket goes and which of the channel's tokens it needs, and
//! `BridgeCx` has that attached on the way out.

use std::fmt;
use std::sync::Arc;
use std::time::Duration;

use crate::dest::{Destination, HostPattern, Method, PathPrefix, Scheme};
use crate::id::{COMPACT_CHARS, CardId, StandingId};
use crate::placement::Placement;
use crate::task::BoxFuture;
use crate::teller::Template;

/// A chat platform CYFR speaks to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Platform {
    Telegram,
    Slack,
    Discord,
    WhatsApp,
}

impl Platform {
    pub const ALL: [Self; 4] = [Self::Telegram, Self::Slack, Self::Discord, Self::WhatsApp];

    /// What a person calls it.
    pub const fn name(self) -> &'static str {
        match self {
            Self::Telegram => "Telegram",
            Self::Slack => "Slack",
            Self::Discord => "Discord",
            Self::WhatsApp => "WhatsApp",
        }
    }

    /// The word a call, a row and an address name it with.
    pub const fn word(self) -> &'static str {
        match self {
            Self::Telegram => "telegram",
            Self::Slack => "slack",
            Self::Discord => "discord",
            Self::WhatsApp => "whatsapp",
        }
    }

    /// The platform `word` names.
    pub fn of(word: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|it| it.word() == word)
    }

    /// The most that one message of it with buttons below it holds, as the
    /// platform counts it: Telegram in the units of UTF-16, every other in
    /// characters.
    pub const fn card_room(self) -> usize {
        match self {
            Self::Telegram => 4_096,
            Self::Slack => 3_000,
            Self::Discord => 2_000,
            Self::WhatsApp => 1_024,
        }
    }

    /// The text it is sent for `body` and the address to open after it, as
    /// its bridge has it. Slack has a button for the address.
    pub fn text(self, body: &str, link: Option<&str>) -> String {
        let text = match link.filter(|_| self != Self::Slack) {
            Some(link) => format!("{body}\n{link}"),
            None => body.to_owned(),
        };
        match self {
            Self::Discord => unmarked(&text),
            Self::Telegram | Self::Slack | Self::WhatsApp => text,
        }
    }

    /// Whether one message of it with buttons below it holds all of a card
    /// that says `body`, and `link` with it. One that takes more has its
    /// buttons below the last of several, and may be there without the others:
    /// nobody says yes to it from that chat.
    pub fn shows_whole(self, body: &str, link: Option<&str>) -> bool {
        let units = |c: char| match self {
            Self::Telegram => c.len_utf16(),
            Self::Discord | Self::Slack | Self::WhatsApp => 1,
        };
        let text = self.text(body, link);
        text.chars().map(units).sum::<usize>() <= self.card_room()
    }
}

/// `text` with nothing in it that Discord takes for markup: it shows what a
/// backslash is before as it is. An address is left whole, since Discord reads
/// one as it stands, backslash and all.
fn unmarked(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let (mut rest, mut begins_line) = (text, true);
    while let Some(c) = rest.chars().next() {
        if rest.starts_with("https://") || rest.starts_with("http://") {
            let end = rest.find(char::is_whitespace).unwrap_or(rest.len());
            out.push_str(&rest[..end]);
            (rest, begins_line) = (&rest[end..], false);
            continue;
        }
        let marks = matches!(c, '\\' | '*' | '_' | '~' | '`' | '|' | '[' | '<');
        let marks_line = begins_line && matches!(c, '#' | '-' | '>');
        if marks || marks_line {
            out.push('\\');
        }
        out.push(c);
        begins_line = c == '\n' || begins_line && c == ' ';
        rest = &rest[c.len_utf8()..];
    }
    out
}

/// One fact of a card.
#[derive(Clone, Copy)]
pub struct CardFact<'a> {
    pub label: &'a str,
    pub value: &'a str,
    /// Somebody else's words, which may say anything.
    pub untrusted: bool,
}

/// A card in the words a chat is told it in, each part of it on a line of its
/// own and whole: how long its texts may be is for whoever raised it to hold.
fn card_body(
    (title, sentence): (&str, Option<&str>),
    facts: &[CardFact<'_>],
    below: Option<&str>,
) -> String {
    let plain = |text: &str| -> String {
        let shown = |c: char| if c.is_control() { ' ' } else { c };
        text.chars().map(shown).collect()
    };
    let mut lines = vec![plain(title)];
    lines.extend(sentence.map(plain));
    lines.extend(facts.iter().map(|fact| {
        let whose = if fact.untrusted {
            " (not checked by CYFR)"
        } else {
            ""
        };
        format!("{}{whose}: {}", plain(fact.label), plain(fact.value))
    }));
    lines.extend(below.map(str::to_owned));
    lines.join("\n")
}

/// What a chat is sent for a card: its text, and where else it is answered.
pub struct CardText<'l> {
    pub body: String,
    pub link: Option<&'l str>,
    /// Whether one message had room for all of it.
    pub is_whole: bool,
}

/// What stands below what a card asks, where its message has room for it.
#[derive(Clone, Copy)]
pub struct Below<'l> {
    /// Whether the chat may allow it.
    pub allows: bool,
    /// Where else it is answered.
    pub link: Option<&'l str>,
    /// How long it may be answered from now on, of one that ends.
    pub left_ms: Option<u64>,
}

/// How long a message may be on its way: a card that is sent as it is raised
/// says all of its time.
const ON_ITS_WAY_MS: u64 = 5_000;

/// How long a card may be answered that has `left_ms`: in whole minutes, and
/// but for those seconds never more than there are. It is the longest for the
/// whole time of a card.
fn answer_within(left_ms: u64) -> String {
    match (left_ms + ON_ITS_WAY_MS) / 60_000 {
        0 => "Answer right now.".to_owned(),
        1 => "Answer within 1 minute.".to_owned(),
        minutes => format!("Answer within {minutes} minutes."),
    }
}

impl Platform {
    /// Whether one message of it holds what a card asks, with nothing below
    /// that. It is of the card alone, whatever its chat may answer.
    pub fn holds_card(self, asked: (&str, Option<&str>), facts: &[CardFact<'_>]) -> bool {
        self.shows_whole(&card_body(asked, facts, None), None)
    }

    /// A card as it is sent to a chat. What is asked goes before what stands
    /// `below` it: the link with the line that says what it is for, how long the
    /// card may be answered, and where it is allowed are left out, in that
    /// order, where they would take another message.
    pub fn card<'l>(
        self,
        asked: (&str, Option<&str>),
        facts: &[CardFact<'_>],
        below: Below<'l>,
    ) -> CardText<'l> {
        let elsewhere = (!below.allows).then_some("To allow this, open CYFR.");
        let more = below.link.map(|_| "There is more you can answer in CYFR.");
        let within = below.left_ms.map(answer_within);
        let lines = |line: Option<&str>, within: Option<&str>| {
            let lines: Vec<_> = line.into_iter().chain(within).collect();
            (!lines.is_empty()).then(|| lines.join("\n"))
        };
        let within = within.as_deref();
        for (below, link, is_whole) in [
            (lines(elsewhere.or(more), within), below.link, true),
            (lines(elsewhere, within), None, false),
            (lines(elsewhere, None), None, false),
        ] {
            let body = card_body(asked, facts, below.as_deref());
            if self.shows_whole(&body, link) {
                return CardText {
                    body,
                    link,
                    is_whole,
                };
            }
        }
        CardText {
            body: card_body(asked, facts, None),
            link: None,
            is_whole: false,
        }
    }
}

/// How a platform's messages arrive.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Transport {
    /// The bridge asks for them, holding a request open.
    Poll,
    /// The bridge holds a socket the platform sends them on.
    Socket,
    /// The platform posts them to this home, each signed as this says.
    Webhook(Signed),
}

/// Where a platform puts the signature of what it posts: in the header
/// `header`, as `prefix` and the HMAC-SHA-256 of the body in hexadecimal.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Signed {
    /// Lowercase.
    pub header: &'static str,
    pub prefix: &'static str,
}

/// What a card is answered with from a chat, by a button of it. No other
/// verdict there is can be given from one, whatever a platform sends.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ChatVerdict {
    Deny,
    Cancel,
    AllowOnce,
}

impl ChatVerdict {
    pub const ALL: [Self; 3] = [Self::Deny, Self::Cancel, Self::AllowOnce];

    /// The word `system.settle` has for it.
    pub const fn word(self) -> &'static str {
        match self {
            Self::Deny => "deny",
            Self::Cancel => "cancel",
            Self::AllowOnce => "allow_once",
        }
    }

    pub fn of(word: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|it| it.word() == word)
    }

    const fn letter(self) -> &'static str {
        match self {
            Self::Deny => "d",
            Self::Cancel => "c",
            Self::AllowOnce => "o",
        }
    }
}

/// Which card a button answers, as it was shown and in which channel, and
/// what with. It is sent to a platform with the button and comes back when
/// that is pressed. Where it comes back in another channel, it is no answer.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct Press {
    pub channel: StandingId,
    pub card: CardId,
    pub revision: u64,
    pub verdict: ChatVerdict,
}

impl Press {
    /// The most bytes one spans: what Telegram has a button carry, which is
    /// the least of any platform.
    pub const MAX_BYTES: usize = 64;

    /// The press `data` spells, or none for anything else: a button of
    /// somebody else's making is no answer to a card.
    pub fn parse(data: &str) -> Option<Self> {
        let (channel, rest) = data.split_at_checked(COMPACT_CHARS)?;
        let (card, rest) = rest.split_at_checked(COMPACT_CHARS)?;
        let (verdict, revision) = rest.split_at_checked(1)?;
        let press = Self {
            channel: StandingId::parse_compact(channel).ok()?,
            card: CardId::parse_compact(card).ok()?,
            revision: revision.parse().ok()?,
            verdict: ChatVerdict::ALL
                .into_iter()
                .find(|it| it.letter() == verdict)?,
        };
        // One spelling, so that one press is one press.
        (press.to_string() == data).then_some(press)
    }
}

/// What it answers with, and not which card or where: that names it to
/// whoever may answer it.
impl fmt::Debug for Press {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a press of {:?}", self.verdict)
    }
}

/// As a button carries it.
impl fmt::Display for Press {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let Self {
            channel,
            card,
            revision,
            verdict,
        } = self;
        let (channel, card) = (channel.compact(), card.compact());
        write!(f, "{channel}{card}{}{revision}", verdict.letter())
    }
}

/// What somebody did in a chat.
#[derive(Clone, PartialEq, Eq)]
pub enum Said {
    /// They wrote this. Whatever it says, it answers no card.
    Text(String),
    /// They pressed a button of a card.
    Pressed(Press),
}

/// How much of it there is, and never what it says.
impl fmt::Debug for Said {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Text(text) => write!(f, "{} bytes", text.len()),
            Self::Pressed(press) => write!(f, "{press:?}"),
        }
    }
}

/// One message a platform delivered. Its text is an outsider's.
#[derive(Clone, PartialEq, Eq)]
pub struct Inbound {
    /// The platform's own ids, as it writes them.
    pub chat: String,
    pub user: String,
    /// The same for the same message delivered twice, and for no other of
    /// the bot's, a press among them.
    pub message: String,
    pub said: Said,
}

impl fmt::Debug for Inbound {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "an inbound message of {:?}", self.said)
    }
}

/// Something to press below a message.
#[derive(Clone, PartialEq, Eq)]
pub struct Button {
    /// At most 20 characters, the least any platform shows.
    pub label: &'static str,
    pub press: Press,
}

/// One message to a platform.
#[derive(Clone, PartialEq, Eq)]
pub struct Outbound {
    pub chat: String,
    /// Shown as it is: nothing in it is markup, and it calls nobody's name.
    pub body: String,
    /// At most 3, the least any platform shows.
    pub buttons: Vec<Button>,
    /// An address to open, shown after the body: where a card is answered
    /// that is not answered here.
    pub link: Option<String>,
}

/// How long it is and what is with it, and never what it says: whoever has
/// the link of a card knows where its person's home is.
impl fmt::Debug for Outbound {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let link = if self.link.is_some() {
            " and a link"
        } else {
            ""
        };
        let (bytes, buttons) = (self.body.len(), self.buttons.len());
        write!(
            f,
            "an outbound message of {bytes} bytes, {buttons} buttons{link}"
        )
    }
}

/// What a platform took of a message, which a bridge sends in as many parts as
/// it takes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Delivered {
    /// Its own id of each part it took now, in their order. It took one at
    /// least.
    pub messages: Vec<String>,
    /// Why the parts after those did not go, where there are any.
    pub missing: Option<BridgeError>,
}

impl Delivered {
    /// What came of a message of which the platform took the parts `messages`
    /// now,
    /// until it was whole or `missing` stopped the rest. One with nothing in
    /// it is no message, and is refused.
    pub fn of(messages: Vec<String>, missing: Option<BridgeError>) -> Result<Self, BridgeError> {
        if messages.is_empty() {
            return Err(missing.unwrap_or(BridgeError::Refused));
        }
        Ok(Self { messages, missing })
    }
}

/// A platform's delivery as it was posted, its signature verified.
#[derive(Clone, PartialEq, Eq)]
pub struct RawPush {
    pub body: Vec<u8>,
}

impl fmt::Debug for RawPush {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a delivery of {} bytes", self.body.len())
    }
}

/// One thing a platform posted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Pushed {
    /// What a person wrote, and when by the platform's clock, in Unix
    /// milliseconds.
    Said(Inbound, u64),
    /// It did not deliver a message it had taken, since the chat's person
    /// wrote too long ago: its own id of that. It takes the same message
    /// once they write again.
    Undelivered(String),
    /// It did not deliver a message it had taken, and will not, however often
    /// it is asked: its own id of that.
    Refused(String),
    /// A message it had taken arrived: its own id of that.
    Arrived(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BridgeError {
    /// The platform's message is none this bridge knows. As the answer to
    /// one that was sent, it says nothing of what became of that.
    Malformed,
    /// The platform refused the channel's credential: the person pairs
    /// again.
    Unauthorized,
    /// It answered with an error, or not at all. Asking again may work.
    Unavailable,
    /// The platform will not take the message, however often it is asked.
    Refused,
    /// The message may have been delivered.
    Uncertain,
    /// The platform lets a bot write only for a while after its person did,
    /// and that is over. It takes the same message once they write again.
    CannotWriteNow,
    /// The channel ended while the bridge was at work.
    Ended,
}

/// Which of a channel's tokens a request is sent with.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Credential {
    /// The bot's own.
    Bot,
    /// The one its connection is opened with, on a platform that has
    /// another for it.
    Opener,
}

/// What a bridge asks of its platform with one of a channel's tokens: a
/// credential that may not go to all of it, or goes elsewhere in a request,
/// carries no chat.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Need {
    pub with: Credential,
    /// No path is any path: the token is in it.
    pub to: Destination,
    /// Where in a request the platform reads the token.
    pub placement: Placement,
}

/// One request a bridge makes of its platform. The token goes where its
/// `Need` says, and is no part of this.
#[derive(Clone, PartialEq, Eq)]
pub struct BridgeRequest {
    pub method: Method,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
    pub credential: Credential,
}

impl fmt::Debug for BridgeRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let (method, credential) = (self.method, self.credential);
        write!(
            f,
            "a {method:?} of {} bytes with the token of {credential:?}",
            self.body.len()
        )
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct BridgeResponse {
    pub status: u16,
    pub body: Vec<u8>,
}

impl fmt::Debug for BridgeResponse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a {} of {} bytes", self.status, self.body.len())
    }
}

/// A WebSocket a bridge has opened to its platform.
#[derive(Clone, PartialEq, Eq)]
pub enum SocketRequest {
    /// At an address the bridge knows, `wss://` and all. The bot's token goes
    /// once, in `message`, where its braces are and when the bridge says
    /// so (`Socket::identifies`).
    WithToken { url: String, message: Template },
    /// At an address the platform made for this one socket, which is as good
    /// as a token: it is said to nobody and written down nowhere. It is at
    /// the host of `near` or one below it, and any other is not dialed.
    Alone { url: String, near: Base },
}

/// Which of the two it is. The address of the second lets whoever has it in.
impl fmt::Debug for SocketRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::WithToken { message, .. } => {
                let (before, after) = message.halves();
                let bytes = before.len() + after.len();
                write!(f, "a socket whose token goes in a message of {bytes} bytes")
            }
            Self::Alone { url, near } => {
                write!(f, "a socket near {} at {} bytes", near.as_str(), url.len())
            }
        }
    }
}

/// What comes next of an open socket.
#[derive(Clone, PartialEq, Eq)]
pub enum Came {
    /// One whole text message.
    Text(String),
    /// It is time for a heartbeat (`Socket::beats`).
    Beat,
    /// The platform closed it, with this code where it said one.
    Closed(Option<u16>),
}

impl fmt::Debug for Came {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Text(text) => write!(f, "a message of {} bytes", text.len()),
            Self::Beat => f.write_str("a beat"),
            Self::Closed(code) => write!(f, "closed with {code:?}"),
        }
    }
}

/// An open socket, as whole text messages either way. Dropping it closes it.
pub trait Socket: Send {
    /// What comes next. One that is given up on loses nothing.
    fn next(&mut self) -> BoxFuture<'_, Result<Came, BridgeError>>;
    fn say(&mut self, text: String) -> BoxFuture<'_, Result<(), BridgeError>>;
    /// Has the message with the token in it go out, the first that the
    /// platform is sent: what was said before goes right behind it. It goes
    /// once, and on a socket opened alone there is none.
    fn identifies(&mut self) -> BoxFuture<'_, Result<(), BridgeError>>;
    /// Has a `Came::Beat` come `every` so often, and the first after some
    /// part of that: not every home's at once.
    fn beats(&mut self, every: Duration);
}

/// What the gateway does for a bridge.
pub trait Sender: Send + Sync {
    fn send(
        &self,
        channel: StandingId,
        request: BridgeRequest,
    ) -> BoxFuture<'_, Result<BridgeResponse, BridgeError>>;

    /// Sends one request whose answer changes nothing, and has nobody wait
    /// for it: a bridge that reads a socket answers its platform there in
    /// time. One of too many at once is not sent.
    fn tells(&self, channel: StandingId, request: BridgeRequest);

    /// Opens a socket. It is closed when the channel it was opened by ends.
    fn open(
        &self,
        channel: StandingId,
        request: SocketRequest,
    ) -> BoxFuture<'_, Result<Box<dyn Socket>, BridgeError>>;
}

/// Where a bridge puts what arrived. Waiting on it holds the platform back.
pub trait Sink: Send + Sync {
    /// `offset` is the platform's own place in its queue, stored once the
    /// message is taken: the bridge resumes from it. None on a platform that
    /// keeps no such place, and asks to be told of each message instead.
    fn take(
        &self,
        message: Inbound,
        offset: Option<String>,
    ) -> BoxFuture<'_, Result<(), BridgeError>>;

    /// Stores a place in the queue that no message is at.
    fn keeps(&self, offset: String) -> BoxFuture<'_, Result<(), BridgeError>>;
}

pub type InboundSink = Arc<dyn Sink>;

/// One channel, by whose right to its bot's token a bridge works.
#[derive(Clone)]
pub struct BridgeCx {
    channel: StandingId,
    /// Where the last message taken from the bot's queue stood, or none
    /// before the first.
    offset: Option<String>,
    sender: Arc<dyn Sender>,
}

impl BridgeCx {
    pub fn new(channel: StandingId, offset: Option<String>, sender: Arc<dyn Sender>) -> Self {
        Self {
            channel,
            offset,
            sender,
        }
    }

    pub fn offset(&self) -> Option<&str> {
        self.offset.as_deref()
    }

    /// Sends one request with this channel's token attached.
    pub fn send(
        &self,
        request: BridgeRequest,
    ) -> BoxFuture<'_, Result<BridgeResponse, BridgeError>> {
        self.sender.send(self.channel, request)
    }

    /// The same for a request whose answer changes nothing: it goes out by
    /// itself.
    pub fn tells(&self, request: BridgeRequest) {
        self.sender.tells(self.channel, request);
    }

    /// Opens a socket by this channel's right to its bot.
    pub fn open(
        &self,
        request: SocketRequest,
    ) -> BoxFuture<'_, Result<Box<dyn Socket>, BridgeError>> {
        self.sender.open(self.channel, request)
    }
}

/// One chat platform. Every method is callable through `dyn`.
pub trait ChatBridge: Send + Sync {
    fn platform(&self) -> Platform;
    fn transport(&self) -> Transport;
    /// Where it sends the tokens of a channel. Nobody pairs a chat by one
    /// that may not go there.
    fn needs(&self) -> Vec<Need>;
    /// For how long after it took a message the platform may still say that
    /// it did not deliver it. None for one that never does.
    fn reports_within(&self) -> Option<Duration> {
        None
    }
    /// Carries in what is written to the bot of a channel, in whichever of
    /// its chats, until that channel ends. A platform keeps one queue for a
    /// bot, so there is one of these for it at a time. Never asked of a
    /// platform that posts what is written.
    fn run<'a>(
        &'a self,
        cx: &'a BridgeCx,
        sink: InboundSink,
    ) -> BoxFuture<'a, Result<(), BridgeError>>;
    /// Everything in what the platform posted, in its order. Asked of one
    /// that posts alone.
    fn parse_push(&self, raw: &RawPush) -> Result<Vec<Pushed>, BridgeError>;
    /// Sends `out` but for its first `taken` parts, which the platform has. The
    /// same message is always the same parts.
    fn send<'a>(
        &'a self,
        cx: &'a BridgeCx,
        out: Outbound,
        taken: usize,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>>;
}

/// The base address of a platform's own API, which is `https`, a host and
/// perhaps a port, and ends in its first slash.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Base {
    text: String,
    host: HostPattern,
    port: u16,
}

/// A base address that is none.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidBase;

impl fmt::Display for InvalidBase {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("not an https address that ends in its first slash")
    }
}

impl std::error::Error for InvalidBase {}

impl Base {
    pub fn parse(text: String) -> Result<Self, InvalidBase> {
        let authority = text.strip_prefix("https://");
        let authority = authority.and_then(|rest| rest.strip_suffix('/'));
        let authority = authority.ok_or(InvalidBase)?;
        let (host, port) = match authority.split_once(':') {
            // A number reads with a sign too, and no address has one.
            Some((host, port)) if port.bytes().all(|b| b.is_ascii_digit()) => {
                (host, port.parse().map_err(|_| InvalidBase)?)
            }
            Some(_) => return Err(InvalidBase),
            None => (authority, 443),
        };
        let host = HostPattern::parse(&host.to_ascii_lowercase());
        match host {
            Ok(host @ HostPattern::Exact(_)) if port > 0 => Ok(Self { text, host, port }),
            _ => Err(InvalidBase),
        }
    }

    pub fn as_str(&self) -> &str {
        &self.text
    }

    /// The address of `path` there, which begins with no slash.
    pub fn at(&self, path: &str) -> String {
        format!("{}{path}", self.text)
    }

    /// Requests by `method` to `path` there, as a credential's destination
    /// has them, or to any path.
    pub fn takes(&self, method: Method, path: Option<&str>) -> Destination {
        let path = path.and_then(|path| PathPrefix::parse(&format!("/{path}")).ok());
        Destination {
            hosts: vec![self.host.clone()],
            scheme: Scheme::Https,
            port: self.port,
            methods: vec![method],
            paths: path.into_iter().collect(),
        }
    }
}

/// `body` in pieces of at most `most` units each, a character counting as
/// many as `units` says. Each is cut after a line where one ends in it, or
/// after a word, and together they are the whole.
pub fn pieces(body: &str, most: usize, units: impl Fn(char) -> usize) -> Vec<&str> {
    let (mut pieces, mut rest) = (Vec::new(), body);
    while !rest.is_empty() {
        let (mut held, mut end) = (0, rest.len());
        let (mut line, mut word) = (None, None);
        for (at, c) in rest.char_indices() {
            held += units(c);
            // A piece holds one character at the least, or there is no end.
            if held > most && at > 0 {
                end = line.or(word).unwrap_or(at);
                break;
            }
            let after = at + c.len_utf8();
            match c {
                '\n' => line = Some(after),
                ' ' => word = Some(after),
                _ => {}
            }
        }
        let (piece, left) = rest.split_at(end);
        pieces.push(piece);
        rest = left;
    }
    pieces
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn a_platform_shows_a_card_whole_where_one_message_holds_it_as_it_counts() {
        for platform in Platform::ALL {
            let room = platform.card_room();
            let body = |chars: usize| "x".repeat(chars);
            assert!(platform.shows_whole(&body(room), None));
            assert!(!platform.shows_whole(&body(room + 1), None));
            // An address is one more line of it, where it is no button.
            let link = "https://home.example/#card";
            let beside = room - link.len() - 1;
            assert!(platform.shows_whole(&body(beside), Some(link)));
            let is_a_button = platform == Platform::Slack;
            assert_eq!(
                platform.shows_whole(&body(beside + 1), Some(link)),
                is_a_button
            );
        }
        let half = |platform: Platform, c: &str| c.repeat(platform.card_room() / 2);
        for (platform, c) in [(Platform::Telegram, "🌧"), (Platform::Discord, "*")] {
            let text = half(platform, c);
            assert!(platform.shows_whole(&text, None));
            assert!(!platform.shows_whole(&format!("{text}x"), None));
        }
        // Discord takes these for markup where they begin a line alone, and
        // nothing for it in an address.
        for text in [
            "a-".repeat(1_000),
            format!("https://x.example/{}", "_".repeat(1_982)),
        ] {
            assert!(Platform::Discord.shows_whole(&text, None));
        }
        assert!(!Platform::Discord.shows_whole(&"-\n".repeat(700), None));
    }

    const CARD: &str = "card_01a09fee-045b-770b-b745-a62792bb8798";
    const CHANNEL: &str = "std_01a09fee-045b-770b-b745-a62792bb8799";
    /// The two as a press has them.
    const OF_A_PRESS: &str = "AaCf7gRbdwu3RaYnkruHmQAaCf7gRbdwu3RaYnkruHmA";

    fn press(verdict: ChatVerdict, revision: u64) -> Press {
        Press {
            channel: StandingId::parse(CHANNEL).unwrap(),
            card: CardId::parse(CARD).unwrap(),
            revision,
            verdict,
        }
    }

    #[test]
    fn nothing_a_bridge_carries_prints_what_it_says() {
        let said = || "between us".to_owned();
        let inbound = |said| Inbound {
            chat: "1".into(),
            user: "2".into(),
            message: "3".into(),
            said,
        };
        let outbound = Outbound {
            chat: "1".into(),
            body: said(),
            buttons: vec![Button {
                label: "Deny",
                press: press(ChatVerdict::Deny, 0),
            }],
            link: Some("https://between.us/#card".into()),
        };
        let push = RawPush {
            body: said().into_bytes(),
        };
        let request = BridgeRequest {
            method: Method::Post,
            url: "https://api.telegram.org/between us".into(),
            headers: vec![("x".into(), said())],
            body: said().into_bytes(),
            credential: Credential::Opener,
        };
        let response = BridgeResponse {
            status: 200,
            body: said().into_bytes(),
        };
        let alone = SocketRequest::Alone {
            url: "wss://wss.slack.com/link/?ticket=between us".into(),
            near: Base::parse("https://slack.com/".into()).unwrap(),
        };
        let with_token = SocketRequest::WithToken {
            url: "wss://between.us/".into(),
            message: Template::parse("between us {}").unwrap(),
        };
        for (shown, says) in [
            (format!("{:?}", inbound(Said::Text(said()))), "10 bytes"),
            (
                format!("{:?}", inbound(Said::Pressed(press(ChatVerdict::Deny, 1)))),
                "a press of Deny",
            ),
            (format!("{outbound:?}"), "10 bytes, 1 buttons and a link"),
            (format!("{push:?}"), "10 bytes"),
            (format!("{request:?}"), "10 bytes with the token of Opener"),
            (format!("{response:?}"), "10 bytes"),
            (format!("{alone:?}"), "near https://slack.com/ at 43 bytes"),
            (format!("{with_token:?}"), "11 bytes"),
            (format!("{:?}", Came::Text(said())), "10 bytes"),
        ] {
            // The bytes of a body are no way around it, and nor are the
            // address of a socket and the ticket in it.
            for hidden in ["between", "98, 101", "ticket", "card_"] {
                assert!(!shown.contains(hidden), "{shown}");
            }
            assert!(shown.contains(says), "{shown}");
        }
    }

    #[test]
    fn a_press_comes_back_as_it_was_sent_and_fits_every_platform() {
        for verdict in ChatVerdict::ALL {
            assert_eq!(ChatVerdict::of(verdict.word()), Some(verdict));
            for revision in [0, 7, (1 << 53) - 1] {
                let sent = press(verdict, revision);
                let data = sent.to_string();
                assert!(data.len() <= Press::MAX_BYTES, "{data}");
                assert_eq!(Press::parse(&data), Some(sent));
            }
        }
        let whole = format!("{OF_A_PRESS}d3");
        assert_eq!(press(ChatVerdict::Deny, 3).to_string(), whole);
        for data in [
            "",
            "deny",
            CARD,
            OF_A_PRESS,
            &format!("{OF_A_PRESS}d"),
            &format!("{OF_A_PRESS}a3"),
            &format!("{OF_A_PRESS}deny3"),
            &format!("{OF_A_PRESS}3"),
            // Another spelling of the same is none.
            &format!("{OF_A_PRESS}d03"),
            &format!("{OF_A_PRESS}d+3"),
            &format!("{OF_A_PRESS}d-3"),
            &format!("{OF_A_PRESS}d3 "),
            &format!(" {whole}"),
            // No id `mint` writes, and what is cut where no character ends.
            &format!("{}d3", "A".repeat(44)),
            &"☂".repeat(16),
        ] {
            assert_eq!(Press::parse(data), None, "{data}");
        }
    }

    /// What only its person's own page may answer has no word here.
    #[test]
    fn no_verdict_but_three_is_given_from_a_chat() {
        for word in ["allow_always", "approve", "sign", "dismiss", "Deny", ""] {
            assert_eq!(ChatVerdict::of(word), None, "{word}");
        }
    }

    #[test]
    fn a_platform_is_known_by_one_word() {
        for platform in Platform::ALL {
            assert_eq!(Platform::of(platform.word()), Some(platform));
            assert!(platform.word().eq_ignore_ascii_case(platform.name()));
        }
        for word in ["", "Telegram", "external", "whats_app"] {
            assert_eq!(Platform::of(word), None, "{word}");
        }
    }

    #[test]
    fn a_base_is_https_to_one_host_and_nothing_else() {
        for base in [
            "https://api.telegram.org/",
            "https://127.0.0.1:8443/",
            "https://bots.example:443/",
        ] {
            let parsed = Base::parse(base.to_owned()).unwrap();
            assert_eq!(parsed.as_str(), base);
            assert_eq!(parsed.at("api/x"), format!("{base}api/x"));
        }
        for base in [
            "http://api.telegram.org/",
            "https://api.telegram.org",
            "https://api.telegram.org/bot/",
            "https://api.telegram.org/?q=/",
            "https://user@api.telegram.org/",
            "https:///",
            "https://a..b/",
            "https://-a.example/",
            "https://*.example.com/",
            "https://bots.example:0/",
            "https://bots.example:65536/",
            "https://bots.example:443:443/",
            "https://bots.example:/",
            "https://bots.example:+443/",
            "https://bots.example:-443/",
            "https://bots.example: 443/",
            "api.telegram.org/",
            "",
        ] {
            assert_eq!(Base::parse(base.to_owned()), Err(InvalidBase), "{base}");
        }
    }

    #[test]
    fn what_a_base_takes_is_a_destination_there_and_nowhere_else() {
        let base = Base::parse("https://Bots.Example:8443/".to_owned()).unwrap();
        for (path, paths) in [
            (None, json!([])),
            (Some(""), json!(["/"])),
            (
                Some("api/chat.postMessage"),
                json!(["/api/chat.postMessage"]),
            ),
        ] {
            let takes = serde_json::to_value(base.takes(Method::Post, path)).unwrap();
            let expected = json!({
                "hosts": ["bots.example"], "scheme": "https", "port": 8443, "methods": ["POST"],
                "paths": paths,
            });
            assert_eq!(takes, expected, "{path:?}");
        }
    }

    #[test]
    fn a_text_is_cut_where_it_reads_best_and_is_whole_together() {
        let utf16 = |c: char| c.len_utf16();
        // Each is two units of UTF-16.
        let line = format!("{}\n", "🌧".repeat(1_000));
        let long = format!("{}{}", line.repeat(3), "word ".repeat(1_000));
        let cut = pieces(&long, 4_096, utf16);
        assert_eq!(cut.concat(), long);
        let held = |piece: &&str| piece.chars().map(utf16).sum::<usize>();
        assert!(cut.iter().all(|piece| held(piece) <= 4_096));
        assert!(cut[0].ends_with('\n') && cut[2].ends_with(' '));
        // One with no place to cut it is cut all the same.
        assert_eq!(pieces(&"x".repeat(5_000), 4_096, utf16).len(), 2);
        assert!(pieces("", 4_096, utf16).is_empty());
        // One whose every character is too long for a piece still ends.
        assert_eq!(pieces("🌧🌧", 1, utf16), ["🌧", "🌧"]);
    }

    #[test]
    fn a_link_stands_on_a_line_of_its_own_but_where_it_is_a_button() {
        let link = Some("https://home.example/#card");
        for platform in Platform::ALL {
            assert_eq!(platform.text("Look", None), "Look");
            let is_a_button = platform == Platform::Slack;
            let text = if is_a_button {
                "Look"
            } else {
                "Look\nhttps://home.example/#card"
            };
            assert_eq!(platform.text("Look", link), text);
        }
    }
}
