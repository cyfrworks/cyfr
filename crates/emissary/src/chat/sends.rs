// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What goes out for a bridge: its requests with its channel's token, which
//! neither it nor the gateway sees, and the sockets it speaks over.

use std::sync::Arc;
use std::time::Duration;

use hyper::Uri;
use prima::chat::{
    Base, BridgeError, BridgeRequest, BridgeResponse, Credential, Sender, Socket, SocketRequest,
};
use prima::dest::Method;
use prima::task::BoxFuture;
use prima::teller::{RequestHead, SendLimits, Template};
use prima::{Class, Refusal, StandingId};
use sanctum::cards::Allowed;
use sanctum::{Attach, Upgrade};
use tokio::sync::Semaphore;
use tokio::time::timeout;

use super::Rights;
use super::socket::{self, Open};
use crate::Home;

/// What one request to a platform may be and take. A request for messages is
/// held open by the platform for less than that.
const LIMITS: SendLimits = SendLimits {
    request_bytes: 256 * 1024,
    response_bytes: 4 * 1024 * 1024,
    timeout_ms: 60_000,
};

/// How long a platform may take to open a socket.
const OPENED_WITHIN: Duration = Duration::from_secs(10);

/// How long a platform may take over what nobody waits for.
const TOLD_WITHIN: Duration = Duration::from_secs(10);

/// Sends for the bridge of a bot.
#[derive(Clone)]
pub(super) struct Attached {
    pub(super) home: Arc<Home>,
    pub(super) rights: Arc<Rights>,
    /// One for each thing that goes on beside.
    pub(super) asides: Arc<Semaphore>,
}

/// Why the teller did not do what a bridge asked.
fn why(refused: &Refusal) -> BridgeError {
    match refused.class {
        Class::Uncertain => BridgeError::Uncertain,
        // The token is not one for that address, or not for a chat.
        Class::Forbidden => BridgeError::Unauthorized,
        Class::InvalidArgument => BridgeError::Refused,
        _ => BridgeError::Unavailable,
    }
}

/// The host and the port of `url`, whose scheme is one that is spoken over
/// TLS.
fn at(url: &Uri) -> Result<(&str, u16), BridgeError> {
    let host = url.host().ok_or(BridgeError::Malformed)?;
    Ok((host, url.port_u16().unwrap_or(443)))
}

impl Attached {
    /// The leave of `channel` to have a token of its go out. Asked for each
    /// time, and last, once all there is to look up was looked up: a chat that
    /// ended meanwhile, or a token that was revoked, has nothing go out.
    async fn allowed(&self, channel: StandingId, with: Credential) -> Result<Allowed, BridgeError> {
        let cards = self.home.sanctum.cards();
        let allowed = match with {
            Credential::Bot => cards.channel(channel).await,
            Credential::Opener => cards.opener(channel).await,
        };
        allowed.map_err(|why| {
            if why.class == Class::Forbidden {
                BridgeError::Ended
            } else {
                BridgeError::Unavailable
            }
        })
    }

    async fn sent(
        &self,
        channel: StandingId,
        request: BridgeRequest,
    ) -> Result<BridgeResponse, BridgeError> {
        let BridgeRequest {
            method,
            url,
            headers,
            body,
            credential,
            placement,
        } = request;
        let target: Uri = url.parse().map_err(|_| BridgeError::Malformed)?;
        let (host, port) = at(&target)?;
        let address = self.home.site.addresses.pin(host, port).await;
        let address = address.map_err(|_| BridgeError::Unavailable)?;
        let allowed = self.allowed(channel, credential).await?;
        let attach = Attach {
            // A chat's leave is for its channel, and names no one request.
            line: allowed.line(),
            head: RequestHead {
                method,
                url,
                headers,
            },
            address,
            placement,
            field: None,
            limits: LIMITS,
            body,
        };
        let custody = self.home.sanctum.custody();
        let answered = custody.send(allowed, attach).await;
        let mut answered = answered.map_err(|refused| why(&refused))?;
        let mut body = Vec::new();
        while let Some(piece) = answered.body.next().await {
            // The teller holds the whole to `LIMITS`.
            body.extend(piece.map_err(|_| BridgeError::Uncertain)?);
        }
        Ok(BridgeResponse {
            status: answered.status,
            body,
        })
    }

    /// Opens a socket whose bot's token goes in a message: the teller has the
    /// connection, and puts it there.
    async fn opens_with_token(
        &self,
        channel: StandingId,
        url: &str,
        message: Template,
    ) -> Result<Open, BridgeError> {
        let rest = url.strip_prefix("wss://").ok_or(BridgeError::Malformed)?;
        let url = format!("https://{rest}");
        let target: Uri = url.parse().map_err(|_| BridgeError::Malformed)?;
        let (host, port) = at(&target)?;
        let address = self.home.site.addresses.pin(host, port).await;
        let address = address.map_err(|_| BridgeError::Unavailable)?;
        let key = socket::key()?;
        let upgrade = Upgrade {
            head: RequestHead {
                method: Method::Get,
                url,
                headers: socket::asks(&key),
            },
            address,
            message,
            timeout_ms: OPENED_WITHIN.as_millis() as u64,
        };
        let allowed = self.allowed(channel, Credential::Bot).await?;
        let custody = self.home.sanctum.custody();
        let relayed = custody.socket(allowed, upgrade).await;
        Open::relayed(relayed.map_err(|refused| why(&refused))?, &key)
    }

    /// Opens a socket at an address its platform made for it, over a
    /// connection of the home's own: there is no token to put anywhere. The
    /// address is one of `near`, or it is not dialed.
    async fn opens_alone(
        &self,
        channel: StandingId,
        url: &str,
        near: &Base,
    ) -> Result<Open, BridgeError> {
        let (host, port, target) = socket::address(url, near).ok_or(BridgeError::Malformed)?;
        let address = self.home.site.addresses.pin(&host, port).await;
        let address = address.map_err(|_| BridgeError::Unavailable)?;
        // The right to the bot is what lets any of this go out.
        drop(self.allowed(channel, Credential::Opener).await?);
        let opened = async {
            let stream = self.home.site.dials.dial(&host, address).await;
            let stream = stream.map_err(|_| BridgeError::Unavailable)?;
            Open::over(stream, (&host, port), target).await
        };
        let opened = timeout(OPENED_WITHIN, opened).await;
        opened.map_err(|_| BridgeError::Unavailable)?
    }
}

impl Sender for Attached {
    fn send(
        &self,
        channel: StandingId,
        request: BridgeRequest,
    ) -> BoxFuture<'_, Result<BridgeResponse, BridgeError>> {
        Box::pin(self.sent(channel, request))
    }

    fn tells(&self, channel: StandingId, request: BridgeRequest) {
        let Ok(aside) = self.asides.clone().try_acquire_owned() else {
            return;
        };
        let (this, one) = (self.clone(), self.home.opened());
        let right = self.rights.of(channel);
        let work = async move {
            tokio::select! {
                () = right.cancelled() => {}
                _ = timeout(TOLD_WITHIN, this.sent(channel, request)) => {}
            }
            drop((aside, one));
        };
        self.home.tasks.effect("chat.aside", Box::pin(work));
    }

    fn open(
        &self,
        channel: StandingId,
        request: SocketRequest,
    ) -> BoxFuture<'_, Result<Box<dyn Socket>, BridgeError>> {
        Box::pin(async move {
            let open = match request {
                SocketRequest::WithToken { url, message } => {
                    self.opens_with_token(channel, &url, message).await?
                }
                SocketRequest::Alone { url, near } => {
                    self.opens_alone(channel, &url, &near).await?
                }
            };
            Ok(Box::new(open) as Box<dyn Socket>)
        })
    }
}
