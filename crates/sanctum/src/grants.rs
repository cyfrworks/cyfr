// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An account at a provider that signs its person in itself: how it is
//! authorized, connected and renewed. The tokens are the teller's and the
//! provider's alone. What is kept here is where each step stands, and the
//! envelopes that say so.
//!
//! An account is authorized as this CYFR's client at the provider, which an
//! administrator stored and which serves everyone the home lets in.

use std::collections::{BTreeMap, BTreeSet};
use std::net::SocketAddr;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use arca::{AthanorRead, Lane, SecurityCap, Store, StoreError, Tx, WallTime};
use prima::b64;
use prima::dest::{Destination, HostPattern, Method, Scheme, Target};
use prima::digest::Digest;
use prima::identity::grammar::Home;
use prima::placement::Placement;
use prima::task::BoxFuture;
use prima::teller::{Binding, CredentialKind, GrantCode, Held, OauthBinding};
use prima::{
    AthanorId, Class, EntryId, Generation, HomeId, OpDecl, Operation, Reason, Refusal, SessionId,
    Stage, StandingId,
};
use tokio::sync::Mutex as Turns;

use crate::authority::StandingKind;
use crate::cards::{Allowed, Also, Arguments, Attachable, Disclosure, recipient};
use crate::channels;
use crate::custody::{
    Attempt, Begun, Exchanged, GrantStep, Granted, Kept, NOT_ITS_ANSWER, NOT_SIGNED, Reader,
    Renewal,
};
use crate::deck::{self, Stands};
use crate::entropy;
use crate::gate::{Basis, Caller, Session};
use crate::handlers::{BINDING, read, stays_first};
use crate::instead::connected_instead;
use crate::live::whose;
use crate::ops::vault::Returns;
use crate::ops::{VaultAuthorize, VaultAuthorizeAnswer, VaultAuthorizeArgs};
use crate::rows::{AskedGrant, EntryRow, EntryState, PendingGrant, SessionRow};
use crate::tables::{Rows, RowsMut};
use crate::vault::{self, NO_ENTRY, NOT_NEXT, VAULT, Vault, VaultEntry};
use crate::{Admitted, Core};

/// How long a person has at their provider's page.
const GRANT_MS: u64 = 600_000;

/// How long before its end a token is renewed: as long as a request it was
/// attached to may take to arrive, or a program it was shown to start.
const RENEW_BEFORE_MS: u64 = 60_000;

/// The home's own page that a provider sends a person back to.
const CALLBACK_PATH: &str = "/auth/oauth/callback";

/// The longest address a browser is sent to.
const MAX_URL_CHARS: usize = 4_096;

/// Nothing waits for what was brought back. It is said alike of what was
/// spent, what came too late, what is somebody else's and what never was.
pub(crate) const NO_GRANT: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("grant_not_found"),
    "This sign-in took too long or was cancelled. Connect the account again.",
);
const NO_CLIENT: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("oauth_client_required"),
    "This CYFR isn't set up for that provider. An administrator can add a client for it.",
);
const CLIENT_CHANGED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("oauth_client_changed"),
    "This CYFR's client at that provider changed. Try again.",
);
const ANOTHER_ACCOUNT: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("another_credential"),
    "This credential is not an account at that provider. Add another.",
);
/// What was shown is kept for its reader until its person ends it for good.
const SHOWN_AND_ENDED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("shown_credential_ended"),
    "A credential this read was deleted, so its result isn't kept.",
);
const NO_SESSION: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("account_needs_session"),
    "Sign in to this CYFR to connect an account.",
);
const NO_WAY_BACK: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("no_browser_address"),
    "The provider has to send your browser back to this CYFR, which has no address a browser \
     can open. An administrator can give it one with `cyfr access browser`.",
);
const SCOPE_UNREAD: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("scope_malformed"),
    "A permission (scope) is one word, without quotes or spaces.",
);
const TOO_MUCH_ASKED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("scopes_too_long"),
    "This asks the provider for too many permissions at once.",
);
const GRANTED_TOO_MUCH: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("scopes_not_kept"),
    "The provider gave this account more permissions than a card can show. Connect it again and \
     ask for fewer.",
);
/// The provider was asked and nothing it granted was kept. It may have taken
/// the code or the refresh token it was asked with, and only its person's
/// allowing the account again gives another.
const RECONNECT: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("grant_unfinished"),
    "The provider didn't finish the sign-in. Connect the account again.",
);
pub(crate) const CLIENT_UNSAID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("client_incomplete"),
    "A client needs a provider and its addresses there. Other credentials have neither.",
);
const CLIENT_ADDRESSES: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("client_addresses_refused"),
    "The client's addresses aren't valid, or its secret may not be sent to one of them.",
);

/// Where a host's name is looked up, and which of its addresses may be
/// dialed. Whoever has the home's one address policy answers it.
pub trait Addresses: Send + Sync {
    /// The one address `host` is dialed at, at `port`.
    fn pin<'a>(&'a self, host: &'a str, port: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>>;
}

/// What a person came back from their provider's page with, as the page of
/// `CALLBACK_PATH` was asked for.
pub struct CameBack {
    pub state: String,
    pub code: GrantCode,
}

impl std::fmt::Debug for CameBack {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a state of {} characters", self.state.len())
    }
}

/// The accounts whose tokens are being changed now. Whoever changes one's
/// takes its turn, and reads the rows again once it has it: tokens are asked
/// for once, however many need them.
#[derive(Default)]
pub(crate) struct Renewals(Mutex<BTreeMap<EntryId, Arc<Turns<()>>>>);

impl Renewals {
    pub(crate) fn of(&self, entry: EntryId) -> Arc<Turns<()>> {
        let mut all = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        all.retain(|_, turn| Arc::strong_count(turn) > 1);
        all.entry(entry).or_default().clone()
    }
}

/// Where `url` goes: its scheme, its host, its port and its path, which is
/// `/` where it names none.
fn place(url: &str) -> Option<(Scheme, &str, u16, &str)> {
    let (scheme, rest) = url.split_once("://")?;
    let (scheme, default) = match scheme {
        "https" => (Scheme::Https, 443),
        "http" => (Scheme::Http, 80),
        _ => return None,
    };
    let (authority, path) = match rest.find('/') {
        Some(at) => rest.split_at(at),
        None => (rest, "/"),
    };
    let (host, port) = match authority.split_once(':') {
        Some((host, port)) => (host, port.parse().ok()?),
        None => (authority, default),
    };
    matches!(HostPattern::parse(host), Ok(HostPattern::Exact(_)))
        .then_some((scheme, host, port, path))
}

/// Where a request with `method` to `url` goes, whatever its query.
pub(crate) fn target(url: &str, method: Method) -> Option<Target<'_>> {
    let page = url.split_once('?').map_or(url, |(page, _)| page);
    let (scheme, host, port, path) = place(page)?;
    Some(Target {
        scheme,
        host,
        port,
        method,
        path,
    })
}

/// Where a token endpoint is. One names its path.
fn endpoint(url: &str) -> Option<(Scheme, &str, u16, &str)> {
    place(url).filter(|_| url.matches('/').count() >= 3)
}

/// Whether a secret bound to `destination` may be sent to the token
/// endpoint `url`, which is over TLS whatever it is bound to: the teller trades
/// at no other.
pub(crate) fn trades_at(destination: &Destination, url: &str) -> Result<(), Refusal> {
    let trades = |(scheme, host, port, path)| {
        let is_secure = scheme == Scheme::Https;
        is_secure
            && destination.covers(&Target {
                scheme,
                host,
                port,
                method: Method::Post,
                path,
            })
    };
    let covered = endpoint(url).is_some_and(trades);
    covered.then_some(()).ok_or(CLIENT_ADDRESSES)
}

/// What a provider's page is asked with, which the home alone says.
const OWN_PARAMETERS: [&str; 10] = [
    "client_id",
    "code_challenge",
    "code_challenge_method",
    "redirect_uri",
    "request",
    "request_uri",
    "response_mode",
    "response_type",
    "scope",
    "state",
];

/// Whether a person may be sent to `url` to sign in: a page over TLS, whose
/// query, if it has one, says nothing the home does.
pub(crate) fn is_a_page(url: &str) -> Result<(), Refusal> {
    let (page, query) = url.split_once('?').unwrap_or((url, ""));
    let secure = place(page).is_some_and(|(scheme, ..)| scheme == Scheme::Https);
    let plain = |b: u8| b.is_ascii_graphic() && !b"\"<>\\^`{|}#".contains(&b);
    // A name that is spelled another way is read as itself by a provider.
    let own = |pair: &str| {
        let name = pair.split('=').next().unwrap_or_default();
        let is_own = |own: &&str| own.eq_ignore_ascii_case(name);
        name.contains('%') || OWN_PARAMETERS.iter().any(is_own)
    };
    // Some providers part them by either.
    let reads = secure && url.bytes().all(plain) && !query.split(['&', ';']).any(own);
    reads.then_some(()).ok_or(CLIENT_ADDRESSES)
}

fn escaped(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for byte in text.bytes() {
        if byte.is_ascii_alphanumeric() || b"-._~".contains(&byte) {
            out.push(char::from(byte));
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
    out
}

/// The provider's page that asks a person's leave for `asked`.
fn page(
    sign_in_url: &str,
    asked: &AskedGrant,
    state: &str,
    challenge: &str,
) -> Result<String, Refusal> {
    let scope = asked.scopes.join(" ");
    let mut said = vec![
        ("response_type", "code"),
        ("client_id", &asked.oauth.client_id),
        ("redirect_uri", &asked.redirect_uri),
        ("state", state),
        ("code_challenge", challenge),
        ("code_challenge_method", "S256"),
    ];
    if !scope.is_empty() {
        said.push(("scope", &scope));
    }
    let said: Vec<_> = said
        .iter()
        .map(|(name, text)| format!("{name}={}", escaped(text)))
        .collect();
    let joins = if sign_in_url.contains('?') { '&' } else { '?' };
    let url = format!("{sign_in_url}{joins}{}", said.join("&"));
    (url.len() <= MAX_URL_CHARS)
        .then_some(url)
        .ok_or(TOO_MUCH_ASKED)
}

/// Whether `person` administers the home: its clients at providers are
/// theirs to store, and serve it for as long as that is so.
pub(crate) fn administers(rows: &Rows<'_, '_>, athanor: AthanorId) -> Result<bool, Refusal> {
    let Some(athanor) = rows.athanor(athanor)?.filter(|row| row.live()) else {
        return Ok(false);
    };
    let person = rows.person(athanor.person)?;
    Ok(person.is_some_and(|row| row.administers()))
}

/// The client that serves the home and that `fits`: the one its
/// administrator would have used first, or else the one that was there
/// first.
fn client(rows: &Rows<'_, '_>, fits: impl Fn(&EntryRow) -> bool) -> Result<EntryRow, Refusal> {
    for row in rows.clients()?.into_iter().filter(fits) {
        if administers(rows, row.athanor)? {
            return Ok(row);
        }
    }
    Err(NO_CLIENT)
}

/// Every provider the home has a client at, once each by its name in lower
/// case, as whichever client serves it spells it.
pub(crate) fn providers(rows: &Rows<'_, '_>) -> Result<BTreeMap<String, String>, Refusal> {
    let mut providers = BTreeMap::new();
    for row in rows.clients()? {
        if administers(rows, row.athanor)?
            && let Some(provider) = row.provider
        {
            let name = provider.to_ascii_lowercase();
            providers.entry(name).or_insert(provider);
        }
    }
    Ok(providers)
}

/// A credential as it is handed to the teller by this opening of the home.
fn attachable(core: &Core, held: Held, bound: Digest) -> Attachable {
    Attachable {
        generation: core.store.generation(),
        bound,
        binding: *held.binding,
        envelope: held.envelope,
        ends_by: None,
    }
}

/// Why an account was not renewed.
struct Unrenewed {
    why: Refusal,
    /// Whether its provider was asked nothing, and may be another time: what there
    /// is of the account is as good as it was.
    is_unasked: bool,
}

impl Unrenewed {
    /// Nothing had left the home as `why` came.
    fn before(why: Refusal) -> Self {
        let passes = [Class::Unavailable, Class::Timeout, Class::RateLimited];
        let is_unasked = passes.contains(&why.class);
        Self { why, is_unasked }
    }
}

impl From<Refusal> for Unrenewed {
    fn from(why: Refusal) -> Self {
        let is_unasked = false;
        Self { why, is_unasked }
    }
}

/// `entry` as it is now, for whoever has leave to use its `revision`. What its
/// person entered, authorized or narrowed since is another credential, which
/// that leave is not for.
pub(crate) fn same(
    rows: &Rows<'_, '_>,
    entry: EntryId,
    revision: u64,
) -> Result<EntryRow, Refusal> {
    let row = rows.entry(entry)?.filter(EntryRow::live);
    let row = row.ok_or(NO_ENTRY)?;
    (row.entered <= revision).then_some(row).ok_or(NOT_NEXT)
}

/// `entry` as it is now, for whoever was given leave to use it as it stood
/// then: `bound` says how that was (`deck::bound`). One that stands otherwise,
/// by its person or by its provider, is not what they were let use.
pub(crate) fn as_bound(
    rows: &Rows<'_, '_>,
    entry: EntryId,
    bound: Digest,
) -> Result<EntryRow, Refusal> {
    let row = rows.entry(entry)?.filter(EntryRow::live);
    let row = row.ok_or(NO_ENTRY)?;
    (deck::bound(&row)? == bound).then_some(row).ok_or(NOT_NEXT)
}

/// The envelope of `row` as it is now.
fn held(rows: &Rows<'_, '_>, row: &EntryRow) -> Result<Held, Refusal> {
    let sealed = rows.envelope(row.id, row.revision)?;
    Ok(sealed.ok_or(StoreError::Corrupt {
        statement: "ENVELOPE",
    })?)
}

/// What the home's rows keep, for the teller's client to ask of (`Kept`). It
/// holds what reads them and nothing of Sanctum's, which holds that client.
pub(crate) struct KeptRows {
    pub(crate) store: Store,
    pub(crate) cap: Arc<SecurityCap>,
}

impl KeptRows {
    fn read<T: Send + 'static>(
        &self,
        look: impl FnOnce(&Rows<'_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> BoxFuture<'_, Result<T, Refusal>> {
        self.read_at(move |rows, _| look(rows))
    }

    /// The same, for what is so until some time.
    fn read_at<T: Send + 'static>(
        &self,
        look: impl FnOnce(&Rows<'_, '_>, u64) -> Result<T, Refusal> + Send + 'static,
    ) -> BoxFuture<'_, Result<T, Refusal>> {
        let cap = self.cap.clone();
        let read = self
            .store
            .read(move |tx| look(&Rows::of(tx.read_security(&cap)), tx.now().0));
        Box::pin(read)
    }
}

impl Kept for KeptRows {
    fn generation(&self) -> Generation {
        self.store.generation()
    }

    fn signing(&self, of: StandingId) -> BoxFuture<'_, Result<Held, Refusal>> {
        self.read_at(move |rows, now| {
            let standing = rows.standing(of)?.ok_or(NOT_SIGNED)?;
            if standing.kind == StandingKind::Channel {
                // The message that pairs a chat is signed like any after it,
                // and comes before the chat acts.
                let carried = channels::carried(rows, of, now)?;
                drop(carried.ok_or(NOT_SIGNED)?);
            } else {
                let athanor = rows.athanor(standing.athanor)?.ok_or(NOT_SIGNED)?;
                match whose(rows, athanor.person, Some(of)) {
                    // It acts no more, or its person does not.
                    Err(why) if why.class == Class::Unauthenticated => return Err(NOT_SIGNED),
                    found => drop(found?),
                }
            }
            let signs = standing.signing.ok_or(NOT_SIGNED)?;
            let kind = CredentialKind::Signing;
            let secret = channels::credential(rows, standing.athanor, signs, kind)?;
            held(rows, &secret.ok_or(NOT_SIGNED)?)
        })
    }

    fn disclosed(&self, to: Reader) -> BoxFuture<'_, Result<Vec<Held>, Refusal>> {
        self.read(move |rows| {
            let shown = rows.disclosures_to(&recipient(&to))?.into_iter();
            let shown: BTreeSet<_> = shown.map(|it| (it.entry, it.revision)).collect();
            // What was shown and cannot be masked is told to nobody.
            let sealed = shown.into_iter().map(|(entry, revision)| {
                let sealed = rows.envelope(entry, revision)?;
                sealed.ok_or(SHOWN_AND_ENDED)
            });
            sealed.collect()
        })
    }

    fn client(&self, of: EntryId) -> BoxFuture<'_, Result<Held, Refusal>> {
        self.read(move |rows| held(rows, &client(rows, |client| client.id == of)?))
    }

    fn renewal(&self, of: EntryId, revision: u64) -> BoxFuture<'_, Result<Renewal, Refusal>> {
        self.read(move |rows| {
            let row = same(rows, of, revision)?;
            Ok(Renewal {
                client: held(rows, &client(rows, |client| client.oauth == row.oauth)?)?,
                account: held(rows, &row)?,
            })
        })
    }
}

/// The client that an account is authorized with, as its person is shown it.
struct Through {
    id: EntryId,
    revision: u64,
    /// Whose it is.
    athanor: AthanorId,
    provider: String,
    oauth: OauthBinding,
    sign_in_url: String,
}

impl Through {
    /// What a confirmation is bound to of it: this client as it is now, and
    /// not another that says the same addresses.
    fn bound(&self) -> String {
        Digest::of(format!("{}@{}", self.id, self.revision).as_bytes()).to_string()
    }
}

/// The most scopes of one account and the most characters of one, as
/// `vault.authorize` takes them, and the most of all together: a card shows
/// them beside as many that the account had before.
const MAX_SCOPES: usize = 64;
const MAX_SCOPE_CHARS: usize = 255;
const MAX_SCOPES_CHARS: usize = 2_048;

/// Whether `scope` is one, as OAuth spells it.
fn is_scope(scope: &str) -> bool {
    let is_in_one = |b: u8| b.is_ascii_graphic() && b != b'"' && b != b'\\';
    (1..=MAX_SCOPE_CHARS).contains(&scope.len()) && scope.bytes().all(is_in_one)
}

/// Whether an account is asked for with `scopes`, kept with them and asked for
/// with them again.
pub(crate) fn are_scopes(scopes: &[String]) -> bool {
    let all: usize = scopes.iter().map(String::len).sum();
    scopes.len() <= MAX_SCOPES
        && all <= MAX_SCOPES_CHARS
        && scopes.iter().all(|scope| is_scope(scope))
}

/// The client `args` ask for an account through, if `athanor` may ask for it
/// as the rows stand.
fn through(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    args: &VaultAuthorizeArgs,
) -> Result<Through, Refusal> {
    let there = rows.entry(args.entry)?;
    vault::next(there.as_ref(), athanor, args.revision)?;
    let at = |provider: Option<&String>| {
        provider.is_some_and(|provider| provider.eq_ignore_ascii_case(&args.provider))
    };
    let made = there.filter(|row| row.state != EntryState::Authorizing);
    let same = |row: EntryRow| row.kind == CredentialKind::Oauth && at(row.provider.as_ref());
    if !made.is_none_or(same) {
        return Err(ANOTHER_ACCOUNT);
    }
    vault::free(rows, athanor, args.entry, &args.name)?;
    vault::is_placed(CredentialKind::Oauth, Some(&args.placement))?;
    let scopes = args.scopes.as_deref().unwrap_or_default();
    if !scopes.iter().all(|scope| is_scope(scope)) {
        return Err(SCOPE_UNREAD);
    }
    if !are_scopes(scopes) {
        return Err(TOO_MUCH_ASKED);
    }
    let at = |its: &String| its.eq_ignore_ascii_case(&args.provider);
    let client = client(rows, |row| row.provider.as_ref().is_some_and(at))?;
    let (Some(oauth), Some(sign_in_url), Some(provider)) =
        (client.oauth, client.sign_in_url, client.provider)
    else {
        return Err(NO_CLIENT);
    };
    Ok(Through {
        id: client.id,
        revision: client.revision,
        athanor: client.athanor,
        provider,
        oauth,
        sign_in_url,
    })
}

/// What its person is shown of the client they connect an account through:
/// where they sign in, where its tokens come from, who said so, which client
/// of the provider's it is, and which it is bound to.
fn shown(athanor: AthanorId, client: &Through) -> Vec<Also> {
    let by = if client.athanor == athanor {
        "You"
    } else {
        "An administrator of this CYFR"
    };
    let tokens = client.oauth.token_endpoint.as_str();
    let id = client.oauth.client_id.as_str();
    vec![
        Also::says("sign_in_url", "You sign in at", client.sign_in_url.as_str()),
        Also::says("exchange_url", "Token address", tokens),
        Also::says("set_by", "Who set these two addresses", by),
        Also::says("client_id", "Client ID", id),
        Also::says(BINDING, "Fingerprint of that client", client.bound()),
    ]
}

/// What its person is shown of `held`, the account whose place is taken by one
/// that is called `name` and is of `client`, bound to `destination` and to go
/// in `placement`, and asked for with `scopes`.
fn taken(
    by: (&Core, &AthanorRead<'_, '_>),
    rows: &Rows<'_, '_>,
    held: Option<&EntryRow>,
    (name, provider, oauth): (&str, &str, &OauthBinding),
    (destination, placement): (&Destination, &Placement),
    scopes: &[String],
) -> Result<Stands, Refusal> {
    let Some(held) = held else {
        return Ok(Stands::default());
    };
    let mut now = EntryRow {
        name: name.to_owned(),
        provider: Some(provider.to_owned()),
        destination: destination.clone(),
        placement: Some(placement.clone()),
        oauth: Some(oauth.clone()),
        scopes: each_once(scopes.to_vec()),
        state: EntryState::Live,
        ..held.clone()
    };
    now.preferred = stays_first(rows, held, &now)?;
    connected_instead(by, rows, Some(held), &now)
}

impl AskedGrant {
    /// The client its person signed for, if it is that still and serves the
    /// home.
    fn client(&self, rows: &Rows<'_, '_>) -> Result<EntryRow, Refusal> {
        let same = |row: &EntryRow| {
            row.id == self.client
                && row.revision == self.client_revision
                && row.oauth.as_ref() == Some(&self.oauth)
        };
        client(rows, same).map_err(|why| {
            if why == NO_CLIENT {
                CLIENT_CHANGED
            } else {
                why
            }
        })
    }

    /// Fails where `held` is not what stood there as its person signed for
    /// this in its place.
    fn is_instead_of(
        &self,
        by: (&Core, &AthanorRead<'_, '_>),
        rows: &Rows<'_, '_>,
        held: Option<&EntryRow>,
    ) -> Result<(), Refusal> {
        let of = (&*self.name, &*self.provider, &self.oauth);
        let to = (&self.destination, &self.placement);
        let taken = taken(by, rows, held, of, to, &self.scopes)?;
        (taken.stood == self.instead).then_some(()).ok_or(NOT_NEXT)
    }
}

/// What a confirmation of `decl` shows its person of the account they connect
/// (`shown`). Fails for what is refused however it is signed. Any other
/// operation shows nothing of this.
pub(crate) fn confirming<'x>(
    core: &Core,
    tx: &impl Tx<'x>,
    basis: &Basis,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<Stands, Refusal> {
    if decl.name != VaultAuthorize::NAME {
        return Ok(Stands::default());
    }
    let own = core.enter(tx, basis).map_err(|why| why.at(Stage::Fresh))?;
    let (rows, athanor) = (&core.rows(tx), own.athanor());
    if let Some(session) = &basis.session {
        back_to(core, rows, session).map_err(|why| why.at(Stage::Fresh))?;
    }
    let args: VaultAuthorizeArgs = read(asked)?;
    let client = through(rows, athanor, &args).map_err(|why| why.at(Stage::Fresh))?;
    let taken = taken_by((core, &tx.read_athanor(&own)), rows, &args, &client);
    let taken = taken.map_err(|why| why.at(Stage::Fresh))?;
    says(athanor, &client, taken).map_err(|why| why.at(Stage::Fresh))
}

/// What a confirmation has to say of `client`, and of the account whose place
/// is `taken`.
fn says(athanor: AthanorId, client: &Through, taken: Stands) -> Result<Stands, Refusal> {
    let mut said = shown(athanor, client);
    said.extend(taken.said);
    Stands::of(said, &taken.stood)
}

/// The same of the account that `args` ask for through `client`.
fn taken_by(
    by: (&Core, &AthanorRead<'_, '_>),
    rows: &Rows<'_, '_>,
    args: &VaultAuthorizeArgs,
    client: &Through,
) -> Result<Stands, Refusal> {
    let of = (&*args.name, &*client.provider, &client.oauth);
    let scopes = args.scopes.as_deref().unwrap_or_default();
    let held = rows.entry(args.entry)?;
    let to = (&args.destination, &args.placement);
    taken(by, rows, held.as_ref(), of, to, scopes)
}

/// The session whoever connects an account asks in, and the address of the home's
/// that the provider sends their browser back to: where they are signed in, which
/// is where they are known, or another that a browser opens.
fn back_to(
    core: &Core,
    rows: &Rows<'_, '_>,
    session: &Session,
) -> Result<(SessionRow, Home), Refusal> {
    let session = rows.session(session.id())?.ok_or(NO_SESSION)?;
    let at = Home::parse(&session.address).ok_or(NO_SESSION)?;
    let home = core.opened_by_a_browser(at).ok_or(NO_WAY_BACK)?;
    Ok((session, home))
}

/// What `call` asks for, if everything about it may be so in `tx`, the page
/// its person signs in at, and what their confirmation has to say.
fn asked<'x>(
    core: &Core,
    tx: &impl Tx<'x>,
    call: &Admitted<VaultAuthorize>,
) -> Result<(AthanorId, AskedGrant, String, Stands), Refusal> {
    let own = call.enter(tx)?;
    let athanor = own.athanor();
    let (rows, args) = (core.rows(tx), call.args());
    let client = through(&rows, athanor, args)?;
    let taken = taken_by((core, &tx.read_athanor(&own)), &rows, args, &client)?;
    let instead = taken.stood;
    let says = says(athanor, &client, taken)?;
    let (session, home) = back_to(core, &rows, call.session().ok_or(NO_SESSION)?)?;
    let asked = AskedGrant {
        client: client.id,
        client_revision: client.revision,
        revision: args.revision,
        name: args.name.clone(),
        provider: client.provider,
        destination: args.destination.clone(),
        placement: args.placement.clone(),
        oauth: client.oauth,
        scopes: args.scopes.clone().unwrap_or_default(),
        redirect_uri: format!("{}{CALLBACK_PATH}", home.as_str()),
        instead,
        session: session.id,
    };
    Ok((athanor, asked, client.sign_in_url, says))
}

/// How a grant's `state` begins, for whom its person comes back to. The page
/// of `CALLBACK_PATH` reads that, and nothing else of it.
const fn prefix(returns: Returns) -> &'static str {
    match returns {
        Returns::Browser => "b.",
        Returns::Native => "n.",
    }
}

/// Begins the grant `call` asks for: its person is to go to the address this
/// answers, and what they come back with is good once and for a while.
pub(crate) async fn begin(
    core: Arc<Core>,
    call: Admitted<VaultAuthorize>,
) -> Result<VaultAuthorizeAnswer, Refusal> {
    let call = Arc::new(call);
    let (_, before, sign_in_url, _) = core
        .store
        .read({
            let (core, call) = (core.clone(), call.clone());
            move |tx| asked(&core, tx, &call)
        })
        .await?;
    let step = GrantStep::Begin;
    let Exchanged::Begun(Begun { attempt, challenge }) =
        core.custody.exchange(before.client, step).await?
    else {
        return Err(NOT_ITS_ANSWER);
    };
    let drawn = b64::encode_url(&entropy::bytes::<32>()?);
    let state = format!("{}{drawn}", prefix(call.args().returns));
    let url = page(&sign_in_url, &before, &state, &challenge)?;
    let hash = Digest::of(state.as_bytes());
    let begun = core.store.write(Lane::Normal, {
        let core = core.clone();
        move |tx| {
            let (athanor, asked, _, says) = asked(&core, tx, &call)?;
            if asked.instead != before.instead {
                return Err(NOT_NEXT);
            }
            if asked != before {
                return Err(CLIENT_CHANGED);
            }
            // Everything that could refuse the change has. The signature is
            // used up in the commit that makes it.
            let signed = call.consume_confirmation(tx)?;
            signed.holds_for(&says)?;
            let (rows, now) = (core.rows_mut(tx), tx.now().0);
            let entry = call.args().entry;
            vault::make_room(&rows, athanor, entry, &asked.name, now)?;
            let expires_at = now + GRANT_MS;
            let grant = Some(PendingGrant {
                hash,
                attempt,
                asked: asked.clone(),
                expires_at,
            });
            match rows.entry(entry)? {
                Some(row) if row.state != EntryState::Authorizing => {
                    rows.set_entry(&EntryRow { grant, ..row })?;
                }
                there => {
                    let row = EntryRow {
                        id: entry,
                        athanor,
                        name: asked.name,
                        kind: CredentialKind::Oauth,
                        provider: Some(asked.provider),
                        destination: asked.destination,
                        placement: Some(asked.placement),
                        disclosable: false,
                        preferred: false,
                        state: EntryState::Authorizing,
                        revision: asked.revision,
                        entered: asked.revision,
                        oauth: Some(asked.oauth),
                        sign_in_url: None,
                        scopes: asked.scopes,
                        expires_at: None,
                        grant,
                    };
                    match there {
                        Some(_) => rows.set_entry(&row)?,
                        None => rows.add_entry(&row)?,
                    }
                }
            }
            Ok(VaultAuthorizeAnswer::Authorizing {
                entry,
                expires_at,
                url,
            })
        }
    });
    begun.await
}

/// Spends the grant that the account `entry` waits for, which `waiting` found
/// in the same transaction, and answers the attempt it was. An account that
/// is not there yet is made of its tokens, or nothing is.
fn spend(rows: &RowsMut<'_, '_>, home: HomeId, entry: EntryId) -> Result<Attempt, Refusal> {
    let mut row = rows.entry(entry)?.ok_or(NO_GRANT)?;
    let PendingGrant { attempt, asked, .. } = row.grant.take().ok_or(NO_GRANT)?;
    // The attempt opens under the binding its client had.
    let client = held(rows, &asked.client(rows)?)?;
    if row.state == EntryState::Authorizing {
        rows.drop_entry(row.id)?;
    } else {
        rows.set_entry(&row)?;
    }
    Ok(Attempt {
        client,
        envelope: attempt,
        redirect_uri: asked.redirect_uri,
        account: Box::new(Binding {
            home,
            athanor: row.athanor,
            entry: row.id,
            revision: asked.revision,
            kind: CredentialKind::Oauth,
            destination: asked.destination,
            placement: Some(asked.placement),
            disclosable: false,
            oauth: Some(asked.oauth),
        }),
    })
}

/// The address `oauth`'s tokens are asked for at.
async fn dial(oauth: &OauthBinding, addresses: &dyn Addresses) -> Result<SocketAddr, Refusal> {
    let (_, host, port, _) = endpoint(&oauth.token_endpoint).ok_or(CLIENT_ADDRESSES)?;
    addresses.pin(host, port).await
}

/// Scopes, each once and in one order: a provider that says them in another
/// says the same.
fn each_once(scopes: Vec<String>) -> Vec<String> {
    let each_once: BTreeSet<_> = scopes.into_iter().collect();
    each_once.into_iter().collect()
}

/// `granted` with its scopes as they are kept. A provider that says it granted
/// nothing says nothing. An account is kept with all that its provider says it
/// may do: where that is more than is kept of one, there are no tokens, and its
/// person connects it again.
fn as_kept(granted: Granted) -> Result<Granted, Refusal> {
    let scopes = granted.scopes.map(each_once);
    let scopes = scopes.filter(|scopes| !scopes.is_empty());
    if !scopes.as_deref().is_none_or(are_scopes) {
        return Err(GRANTED_TOO_MUCH);
    }
    Ok(Granted { scopes, ..granted })
}

/// The tokens of a step that hands some over.
fn tokens(came_to: Exchanged) -> Result<Granted, Refusal> {
    match came_to {
        Exchanged::Granted(granted) => as_kept(granted),
        Exchanged::Begun(_) => Err(NOT_ITS_ANSWER),
    }
}

impl Vault {
    /// Connects the account a person authorized, once they are back from
    /// their provider's page. `caller` is whoever brought `came`: a grant is
    /// spent in the session that asked for it, and by nobody that its person
    /// or anyone else handed it to. It is spent before the provider is
    /// asked, so that what came of it is never asked twice; where the
    /// provider then hands over nothing, or its person asked for the account
    /// again meanwhile, an account that was there is as it was, and one that
    /// was not is not.
    pub async fn connect(
        &self,
        caller: &Caller,
        came: CameBack,
        addresses: &dyn Addresses,
    ) -> Result<VaultEntry, Refusal> {
        let core = &self.core;
        let Caller::Person(caller) = caller else {
            return Err(NO_GRANT);
        };
        let session = caller.session().cloned().ok_or(NO_GRANT)?;
        let (person, asks) = (caller.person(), session.id());
        let device = caller.device().cloned();
        let hash = Digest::of(came.state.as_bytes());
        let looked = core.store.read({
            let core = core.clone();
            move |tx| {
                let rows = core.rows(tx);
                let basis = Basis {
                    found: core.judge.whose(&rows, person, None)?,
                    session: Some(session),
                    device,
                    execution: None,
                    taking: None,
                    reduces: false,
                    of_the_home: false,
                };
                let own = core.enter(tx, &basis)?;
                let by = (&*core, &tx.read_athanor(&own));
                let now = tx.now().0;
                let waits = core
                    .judge
                    .waiting(by, &rows, own.athanor(), asks, &hash, now)?;
                Ok::<_, Refusal>((Arc::new(basis), waits))
            }
        });
        let (basis, (entry, asked)) = looked.await?;
        let turn = core.renewals.of(entry);
        let _turn = turn.lock().await;
        let address = dial(&asked.oauth, addresses).await?;
        // The wait and the lookup took their time: the grant is spent, and the
        // provider asked, for who a transaction of the writer finds signed in
        // still, and for what waits for them there.
        let attempt = core.store.write(Lane::Normal, {
            let (core, basis) = (core.clone(), basis.clone());
            move |tx| {
                let own = core.enter(tx, &basis)?;
                let (rows, now) = (core.rows_mut(tx), tx.now().0);
                let by = (&*core, &tx.read_athanor(&own));
                let (entry, _) = core
                    .judge
                    .waiting(by, &rows, own.athanor(), asks, &hash, now)?;
                spend(&rows, core.store.home(), entry)
            }
        });
        let traded = core.custody.trade(attempt.await?, came.code, address);
        let Granted {
            account,
            expires_at,
            scopes,
        } = as_kept(finished(traded.await)?)?;
        let connected = core.store.write(Lane::Normal, {
            let core = core.clone();
            move |tx| {
                let own = core.enter(tx, &basis)?;
                let (athanor, by) = (own.athanor(), (&*core, &tx.read_athanor(&own)));
                let (rows, now) = (core.rows_mut(tx), tx.now().0);
                let there = rows.entry(entry)?;
                // This one was spent, so what waits there was asked for since:
                // that stands, and what this came to is dropped.
                if there.as_ref().is_some_and(|there| there.grant.is_some()) {
                    return Err(NO_GRANT);
                }
                let binding = &account.binding;
                vault::next(there.as_ref(), athanor, binding.revision)?;
                asked.is_instead_of(by, &rows, there.as_ref())?;
                // It is renewed through that client, or through none.
                drop(asked.client(&rows)?);
                vault::free(&rows, athanor, entry, &asked.name)?;
                vault::make_room(&rows, athanor, entry, &asked.name, now)?;
                let mut row = EntryRow {
                    id: entry,
                    athanor,
                    name: asked.name,
                    kind: CredentialKind::Oauth,
                    provider: Some(asked.provider),
                    destination: binding.destination.clone(),
                    placement: binding.placement.clone(),
                    disclosable: binding.disclosable,
                    preferred: false,
                    state: EntryState::Live,
                    revision: binding.revision,
                    entered: binding.revision,
                    oauth: binding.oauth.clone(),
                    sign_in_url: None,
                    scopes: scopes.unwrap_or_else(|| each_once(asked.scopes)),
                    expires_at,
                    grant: None,
                };
                match &there {
                    Some(held) => {
                        row.preferred = stays_first(&rows, held, &row)?;
                        rows.set_entry(&row)?;
                        deck::gives_instead(by, &rows, held, &row)?;
                    }
                    None => rows.add_entry(&row)?,
                }
                vault::keep(&rows, &account)?;
                rows.signal(VAULT);
                vault::known(row).ok_or(NO_ENTRY)
            }
        });
        connected.await
    }

    /// Whether a token that is good until `expires_at` has run out at `now`,
    /// or is about to: `renewed` renews it.
    pub fn runs_out(expires_at: Option<u64>, now: WallTime) -> bool {
        expires_at.is_some_and(|at| at <= now.0.saturating_add(RENEW_BEFORE_MS))
    }

    /// `allowed` with its account's token good for a while: whoever is about
    /// to attach a credential, or to show one, takes it through here first.
    /// An account whose token is about to run out is renewed, once however
    /// many ask, and what it is renewed to is kept before it is used. Leave
    /// to show one is of what there is by then, and that is written down as
    /// shown before this answers it. An account that is another since, or that
    /// may do something else since it was renewed, by this very call too, is
    /// refused (`as_bound`): its tokens are kept, and its person is asked
    /// anew. Permission for anything else comes back as it was. A provider that
    /// does not renew it leaves the account as it was, and this says why.
    pub async fn renewed(
        &self,
        allowed: Allowed,
        addresses: &dyn Addresses,
    ) -> Result<Allowed, Refusal> {
        self.renewed_for(allowed, None, addresses).await
    }

    /// The same for what is over `within` a time. Where its account could not be
    /// renewed, and the provider was asked nothing yet, the token there is serves
    /// whatever ends before that does, and is good for no longer (`Allowed::lasts`). It
    /// is shown to no code.
    pub async fn renewed_for(
        &self,
        allowed: Allowed,
        within: Option<Duration>,
        addresses: &dyn Addresses,
    ) -> Result<Allowed, Refusal> {
        let core = &self.core;
        let shown = allowed.disclosure.as_ref().map(|shown| shown.held());
        let (entry, revision, bound) = match allowed.credential.as_deref().or(shown) {
            Some(it) if it.binding.kind == CredentialKind::Oauth => {
                (it.binding.entry, it.binding.revision, it.bound)
            }
            _ => return Ok(allowed),
        };
        let turn = core.renewals.of(entry);
        let _turn = turn.lock().await;
        let look = || {
            core.store.read({
                let core = core.clone();
                move |tx| {
                    let rows = core.rows(tx);
                    let row = as_bound(&rows, entry, bound)?;
                    let due = Self::runs_out(row.expires_at, tx.now());
                    let current = held(&rows, &row)?;
                    let due = due.then_some(row.oauth.zip(row.expires_at)).flatten();
                    Ok::<_, Refusal>((due, current))
                }
            })
        };
        let (due, mut current) = look().await?;
        let mut ends_by = None;
        if let Some((oauth, expires_at)) = due {
            match self.renews((entry, revision), &oauth, addresses).await {
                Ok((renewed, stands)) if stands == bound => current = renewed,
                Ok(_) => return Err(NOT_NEXT),
                Err(Unrenewed { why, is_unasked }) => {
                    let now = core.store.now();
                    let within = within.and_then(|it| u64::try_from(it.as_millis()).ok());
                    let over = within.and_then(|within| now.0.checked_add(within));
                    // What code is shown goes with nobody knows what.
                    let is_shown = allowed.disclosure.is_some();
                    if is_shown || !is_unasked || over.is_none_or(|over| over > expires_at) {
                        return Err(why);
                    }
                    ends_by = Some(expires_at);
                }
            }
        }
        let Some(shown) = allowed.disclosure else {
            let credential = Some(Box::new(Attachable {
                ends_by,
                ..attachable(core, current, bound)
            }));
            return Ok(Allowed {
                credential,
                ..allowed
            });
        };
        let disclosure = if revision == current.binding.revision {
            shown
        } else {
            self.shows_renewed(*shown).await?
        };
        Ok(Allowed {
            disclosure: Some(disclosure),
            ..allowed
        })
    }

    /// Renews the account `entry`, which was at `revision` as leave to use it was
    /// given, and answers its new tokens and how it stands with them.
    async fn renews(
        &self,
        (entry, revision): (EntryId, u64),
        oauth: &OauthBinding,
        addresses: &dyn Addresses,
    ) -> Result<(Held, Digest), Unrenewed> {
        let custody = &self.core.custody;
        let address = dial(oauth, addresses).await.map_err(Unrenewed::before)?;
        let step = || GrantStep::Refresh { revision, address };
        let came_to = match custody.exchange(entry, step()).await {
            // The teller remembers what it came to, and says it again. The
            // provider may have been asked by then, whatever this one says.
            Err(why) if why.class == Class::Uncertain => {
                finished(custody.exchange(entry, step()).await)?
            }
            came_to => came_to.map_err(Unrenewed::before)?,
        };
        Ok(self.keep_renewed(tokens(came_to)?).await?)
    }

    /// Leave to show what `shown` is of as it is now, written down beside what
    /// was.
    async fn shows_renewed(&self, shown: Disclosure) -> Result<Box<Disclosure>, Refusal> {
        let core = self.core.clone();
        let written = self.core.store.write(Lane::Normal, move |tx| {
            let rows = core.rows_mut(tx);
            let was = shown.held();
            let row = as_bound(&rows, was.binding.entry, was.bound)?;
            let current = attachable(&core, held(&rows, &row)?, was.bound);
            Ok(Box::new(shown.renewed(&rows, current, tx.now().0)?))
        });
        written.await
    }

    /// Keeps an account's new tokens as its next revision, and answers them and
    /// how the account stands with them.
    async fn keep_renewed(&self, granted: Granted) -> Result<(Held, Digest), Refusal> {
        let Granted {
            account,
            expires_at,
            scopes,
        } = granted;
        let core = self.core.clone();
        let kept = self.core.store.write(Lane::Normal, move |tx| {
            let rows = core.rows_mut(tx);
            let binding = &account.binding;
            let row = rows.entry(binding.entry)?.filter(EntryRow::live);
            let mut row = row.ok_or(NO_ENTRY)?;
            vault::next(Some(&row), binding.athanor, binding.revision)?;
            let was = deck::bound(&row)?;
            row.revision = binding.revision;
            row.expires_at = expires_at;
            row.scopes = scopes.unwrap_or(row.scopes);
            // Its person may be at the provider's page meanwhile, for the
            // revision after.
            if let Some(grant) = &mut row.grant {
                grant.asked.revision = row.revision + 1;
            }
            rows.set_entry(&row)?;
            vault::keep(&rows, &account)?;
            rows.signal(VAULT);
            let bound = deck::bound(&row)?;
            // Its provider may let it do something else from now on.
            if bound != was {
                deck::ends_before(&rows, &row)?;
            }
            Ok::<_, Refusal>((account, bound))
        });
        kept.await
    }
}

/// What an exchange came to for whoever waits on it. One that may have
/// reached the provider and brought nothing back is not asked again with
/// what it was asked with: its person connects the account anew.
fn finished<T>(came_to: Result<T, Refusal>) -> Result<T, Refusal> {
    came_to.map_err(|why| match why.class {
        Class::Uncertain => RECONNECT,
        _ => why,
    })
}

/// The account of `athanor` whose person is back in `session` with what
/// hashes to `brought`, and what they asked for, if it waits for that at
/// `now` (`Keeping::waiting`).
pub(crate) fn waiting(
    by: (&Core, &AthanorRead<'_, '_>),
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    session: SessionId,
    brought: &Digest,
    now: u64,
) -> Result<(EntryId, AskedGrant), Refusal> {
    let row = rows.entry_of_grant(brought)?;
    let held = row.filter(|row| row.athanor == athanor).ok_or(NO_GRANT)?;
    let waits = |it: &PendingGrant| it.asked.session == session && now < it.expires_at;
    let grant = held.grant.clone().filter(waits).ok_or(NO_GRANT)?;
    // Said before the grant is spent on it.
    vault::free(rows, athanor, held.id, &grant.asked.name)?;
    grant.asked.is_instead_of(by, rows, Some(&held))?;
    Ok((held.id, grant.asked))
}

#[cfg(test)]
mod tests {
    use prima::dest::PathPrefix;

    use super::*;

    const PAGE: &str = "https://id.example/o/authorize";

    #[test]
    fn a_page_is_one_over_tls_that_says_nothing_the_home_says() {
        for url in [
            PAGE,
            "https://id.example",
            "https://id.example?prompt=consent",
            "https://id.example:8443/a?access_type=offline&prompt=consent",
        ] {
            assert_eq!(is_a_page(url), Ok(()), "{url}");
        }
        for url in [
            "",
            "id.example/o",
            "http://id.example/o",
            "javascript:alert(1)",
            "https://me@id.example/o",
            "https://ID.example/o",
            "https://id.example/o#part",
            "https://id.example/o?prompt=consent;redirect_uri=https://elsewhere.example",
            "https://id.example/o?Redirect_URI=https://elsewhere.example",
            "https://id.example/o o",
            "https://id.example/o?state=mine",
            "https://id.example/o?a=b&redirect_uri=https://else.example",
            "https://id.example/o?st%61te=mine",
        ] {
            assert_eq!(is_a_page(url), Err(CLIENT_ADDRESSES), "{url}");
        }
    }

    #[test]
    fn a_clients_secret_covers_where_it_is_traded() {
        let destination = Destination {
            hosts: vec![HostPattern::parse("id.example").unwrap()],
            scheme: Scheme::Https,
            port: 443,
            methods: vec![Method::Post],
            paths: vec![PathPrefix::parse("/token").unwrap()],
        };
        assert_eq!(trades_at(&destination, "https://id.example/token"), Ok(()));
        for url in [
            "https://id.example/other",
            "https://else.example/token",
            "http://id.example/token",
            "https://id.example:8443/token",
            "https://id.example/token?a=b",
            "https://id.example",
            "/token",
        ] {
            let traded = trades_at(&destination, url);
            assert_eq!(traded, Err(CLIENT_ADDRESSES), "{url}");
        }
        // One that goes there in the clear is traded there by nobody.
        let clear = Destination {
            scheme: Scheme::Http,
            port: 80,
            ..destination.clone()
        };
        let traded = trades_at(&clear, "http://id.example/token");
        assert_eq!(traded, Err(CLIENT_ADDRESSES));
        let read = Destination {
            methods: vec![Method::Get],
            ..destination
        };
        let traded = trades_at(&read, "https://id.example/token");
        assert_eq!(traded, Err(CLIENT_ADDRESSES));
    }

    #[test]
    fn a_page_is_asked_with_everything_escaped_and_once() {
        let asked = |scopes: &[&str]| AskedGrant {
            client: EntryId::mint(1, [1; 10]),
            client_revision: 1,
            revision: 1,
            name: "Mail".to_owned(),
            provider: "Example".to_owned(),
            destination: Destination {
                hosts: Vec::new(),
                scheme: Scheme::Https,
                port: 443,
                methods: Vec::new(),
                paths: Vec::new(),
            },
            placement: Placement::declared("authorization: Bearer {}"),
            oauth: OauthBinding {
                token_endpoint: "https://id.example/token".to_owned(),
                client_id: "a client&id".to_owned(),
            },
            scopes: scopes.iter().map(ToString::to_string).collect(),
            redirect_uri: "https://home.example/auth/oauth/callback".to_owned(),
            instead: None,
            session: SessionId::mint(1, [1; 10]),
        };
        let own = "response_type=code&client_id=a%20client%26id\
                   &redirect_uri=https%3A%2F%2Fhome.example%2Fauth%2Foauth%2Fcallback\
                   &state=st&code_challenge=ch&code_challenge_method=S256";
        assert_eq!(
            page(PAGE, &asked(&["mail.read", "x"]), "st", "ch"),
            Ok(format!("{PAGE}?{own}&scope=mail.read%20x"))
        );
        let offline = format!("{PAGE}?access_type=offline");
        assert_eq!(
            page(&offline, &asked(&[]), "st", "ch"),
            Ok(format!("{offline}&{own}"))
        );
        let long = "s".repeat(255);
        let many = page(PAGE, &asked(&[long.as_str(); 20]), "st", "ch");
        assert_eq!(many, Err(TOO_MUCH_ASKED));
    }

    #[test]
    fn an_account_nobody_changes_keeps_no_turn() {
        let renewals = Renewals::default();
        let entry = |n| EntryId::mint(1, [n; 10]);
        let first = renewals.of(entry(1));
        assert!(Arc::ptr_eq(&first, &renewals.of(entry(1))));
        renewals.of(entry(2));
        renewals.of(entry(3));
        assert_eq!(renewals.0.lock().unwrap().len(), 2);
        assert!(Arc::ptr_eq(&first, &renewals.of(entry(1))));
    }
}
