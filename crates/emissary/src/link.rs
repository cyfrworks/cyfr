// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What comes in by the tunnel's listener (`contracts/vectors/link.json`): the
//! link service's control channel, and every request it passes on for an
//! installation.
//!
//! The control channel is the one request that names no peer: it carries
//! the link's secret, and speaks `cyfr-link-control/v1`. Every other names
//! exactly one, and is answered as far as that peer reaches, which Sanctum
//! says. A peer that reaches nothing is told the same of what there is and
//! of what there is not, so it learns no route.

use std::io::Cursor;
use std::pin::pin;
use std::sync::Arc;
use std::time::Duration;

use hyper::HeaderMap;
use hyper::body::Bytes;
use hyper::header::{HeaderName, SEC_WEBSOCKET_PROTOCOL};
use prima::link::{FromEndpoint, FromService, PROTOCOL, PeerKey};
use prima::{AdmissionEntry, Class, GateRejection, Refusal};
use sanctum::{LINK_REFUSED, LinkChannel, Reach};
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, BufReader};
use tokio::sync::mpsc;
use tokio::time::timeout;

use crate::routes::{Admission, Found};
use crate::serve::surface;
use crate::socket::{self, Broken, Closing, Incoming, Reader};
use crate::{Home, site};

/// How long the link service may say nothing. It reports its peers twice a
/// minute.
const SILENT_WITHIN: Duration = Duration::from_secs(120);
/// How long it may take to take one thing that is said.
const WRITE_WITHIN: Duration = Duration::from_secs(20);
/// What a frame that is no message of the service's closes the channel
/// with.
const NO_MESSAGE: u16 = 1008;

const NO_PEER: Refusal = surface(
    Class::InvalidArgument,
    "link_peer_unnamed",
    "This names no installation.",
);

/// The installation a request came through the link by.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Through {
    pub(crate) peer: PeerKey,
    /// It reaches only what someone who is joining does.
    pub(crate) joining: bool,
}

/// Whether the peer a request names may have what it asks for: the route
/// that was `found` for it, if there is one. One that names no peer is
/// nobody's, and is told so.
pub(crate) async fn admits(
    home: &Home,
    found: &Found<'_>,
    headers: &HeaderMap,
) -> Result<Through, GateRejection> {
    let peer = site::peer(headers).ok_or(NO_PEER)?;
    let link = home.sanctum.link();
    let route = match found {
        Found::Route(route, _) => Some(*route),
        Found::OtherVerb(_) | Found::None => None,
    };
    let is_of = |entries: &[AdmissionEntry]| {
        route.is_some_and(
            |route| matches!(route.admission, Admission::Entry(entry) if entries.contains(&entry)),
        )
    };
    let (reaches, joining) = match link.reach(&peer).await? {
        Reach::Standing(_) => (true, false),
        // What sets the home up, and nothing a person of it would see.
        Reach::Provisional => {
            let setup = [
                AdmissionEntry::ShellAssets,
                AdmissionEntry::Setup,
                AdmissionEntry::HomeProof,
                AdmissionEntry::DeviceChannel,
            ];
            (is_of(&setup), false)
        }
        // Which home this is, where accounts live, and a device's hello.
        Reach::Joining => {
            link.asks(&peer)?;
            let discovery = route.is_some_and(|route| route.path == "/login");
            let hello = [AdmissionEntry::HomeProof, AdmissionEntry::DeviceChannel];
            (discovery || is_of(&hello), true)
        }
        Reach::Refused => (false, false),
    };
    if reaches {
        Ok(Through { peer, joining })
    } else {
        Err(LINK_REFUSED.into())
    }
}

/// The header that agrees the control channel's protocol, for a request
/// that offers it and is the link service's own.
pub(crate) fn agreed(home: &Home, headers: &HeaderMap) -> Result<HeaderName, GateRejection> {
    let offered = headers.get_all(SEC_WEBSOCKET_PROTOCOL).iter();
    let mut offered = offered
        .filter_map(|it| it.to_str().ok())
        .flat_map(|it| it.split(','));
    let offers = offered.any(|it| it.trim() == PROTOCOL);
    if offers && home.site.is_link_service(headers) {
        Ok(SEC_WEBSOCKET_PROTOCOL)
    } else {
        Err(LINK_REFUSED.into())
    }
}

/// The next peer the link service is to drop, and never while its channel
/// has not said its link.
async fn dropped(open: Option<&mut LinkChannel>) -> PeerKey {
    match open {
        Some(open) => open.dropped().await,
        None => std::future::pending().await,
    }
}

async fn says<W: AsyncWrite + Unpin>(to: &mut W, message: FromEndpoint) -> bool {
    let text = message.write();
    let said = socket::say(to, &text);
    matches!(timeout(WRITE_WITHIN, said).await, Ok(Ok(())))
}

/// Carries the control channel until either end closes it. `early` is what
/// came over it before it was a socket.
pub(crate) async fn carry<S>(home: Arc<Home>, stream: S, early: Bytes)
where
    S: AsyncRead + AsyncWrite + Send + Unpin + 'static,
{
    let (read, mut to) = tokio::io::split(stream);
    let mut reader = Reader::new(BufReader::new(Cursor::new(early).chain(read)));
    let (heard, mut inbox) = mpsc::channel(8);
    // Whoever reads loses their place when they stop, so one reads to the
    // end and hands on what there was.
    let reads = async {
        loop {
            let next = reader.next().await;
            let over = next.is_err();
            if heard.send(next).await.is_err() || over {
                return;
            }
        }
    };
    let works = async {
        let closing = home.closing();
        // The channel is open once the service has said its link, and for
        // as long as this is kept.
        let mut open: Option<LinkChannel> = None;
        let code = loop {
            let heard = tokio::select! {
                heard = timeout(SILENT_WITHIN, inbox.recv()) => heard,
                peer = dropped(open.as_mut()) => {
                    if says(&mut to, FromEndpoint::Drop(peer)).await {
                        continue;
                    }
                    return;
                }
                () = closing.cancelled() => break Closing::GoingAway.code(),
            };
            let text = match heard {
                Ok(Some(Ok(Incoming::Text(text)))) => text,
                Ok(Some(Ok(Incoming::Ping(ping)))) => {
                    let ponged = socket::pong(&mut to, &ping);
                    if matches!(timeout(WRITE_WITHIN, ponged).await, Ok(Ok(()))) {
                        continue;
                    }
                    return;
                }
                Ok(Some(Ok(Incoming::Pong))) => continue,
                Ok(Some(Ok(Incoming::Close) | Err(Broken::Cut)) | None) => return,
                Ok(Some(Err(Broken::Refused(why)))) => break why.code(),
                Err(_) => break Closing::Done.code(),
            };
            match (FromService::read(&text), &open) {
                (Some(FromService::Link { port, address }), None) => {
                    let link = home.sanctum.link();
                    match link.channel_open(port, &address).await {
                        Ok(Some(channel)) => open = Some(channel),
                        // The service comes again, and the home may know by then.
                        Ok(None) | Err(_) => break Closing::Done.code(),
                    }
                }
                (Some(FromService::Admit(key)), Some(channel)) => {
                    // No answer where the home could not say: that is no
                    // refusal, and the key asks again.
                    let answer = channel.admit(key).await;
                    let answer = answer.map(|admit| FromEndpoint::Answer { key, admit });
                    if let Some(answer) = answer
                        && !says(&mut to, answer).await
                    {
                        return;
                    }
                }
                (Some(FromService::Peers(peers)), Some(channel)) => {
                    channel.reconcile(peers).await;
                }
                // A second link, anything before the first, and what is no
                // message of the service's.
                _ => break NO_MESSAGE,
            }
        };
        let closed = socket::close_with(&mut to, code, "");
        let _ = timeout(WRITE_WITHIN, closed).await;
    };
    let (mut reads, mut works) = (pin!(reads), pin!(works));
    tokio::select! {
        () = &mut works => {}
        () = &mut reads => works.await,
    }
}
