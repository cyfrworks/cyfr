// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The vault's operations: what is known of each credential, and the sealed
//! bytes of it.

use std::sync::Arc;

use arca::{Lane, Tx};
use prima::confirm::Unconfirmable;
use prima::dest::Destination;
use prima::task::BoxFuture;
use prima::teller::{Binding, CredentialKind, Held, OauthBinding, Sealed, TellerRefusal};
use prima::{AthanorId, Class, EntryId, HomeId, OpDecl, Operation, Reason, Refusal, Stage, json};
use serde::de::DeserializeOwned;

use crate::called::quoted;
use crate::cards::{Also, Arguments, Called, Says};
use crate::custody::refusal;
use crate::deck::{Stands, gives_instead, is_read, is_sent};
use crate::gate::{Basis, Found};
use crate::grants::{self, CLIENT_UNSAID};
use crate::instead::stored_instead;
use crate::ops::vault::{Client, Entry, EntryKind, EntryState as State, Listed, ProviderHere};
use crate::ops::{
    VaultAuthorize, VaultAuthorizeAnswer, VaultHandlers, VaultIntake, VaultIntakeAnswer, VaultList,
    VaultListAnswer, VaultProviders, VaultProvidersAnswer, VaultPut, VaultPutAnswer, VaultPutArgs,
    VaultRevoke, VaultRevokeAnswer, VaultUpdate, VaultUpdateAnswer,
};
use crate::rows::{EntryRow, EntryState, Kept};
use crate::tables::{Rows, RowsMut};
use crate::vault::{self, NO_ENTRY, NOT_NEXT, VAULT};
use crate::{Admitted, Core, Repeat, Sanctum, ops, shares};

/// How many credentials one page holds.
const PAGE: usize = 32;

const NOT_AN_ADMINISTRATORS: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("client_needs_administrator"),
    "A client serves everyone here. Only an administrator adds one.",
);

const SHOWN_OR_NOT: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("disclosure_unfit"),
    "Code is always shown a bundle, it may be shown an API key, and it is shown nothing else.",
);
const SENT_OR_NOT: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("destination_unfit"),
    "A bundle and a signing secret are sent nowhere. Everything else says where it may be sent.",
);

const AN_ACCOUNT: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("account_connected"),
    "This is an account at a provider. Connect it again instead.",
);

const fn kind_of(kind: ops::vault::CredentialKind) -> CredentialKind {
    match kind {
        ops::vault::CredentialKind::ApiKey => CredentialKind::ApiKey,
        ops::vault::CredentialKind::Bundle => CredentialKind::Bundle,
        ops::vault::CredentialKind::OauthClient => CredentialKind::OauthClient,
        ops::vault::CredentialKind::Registry => CredentialKind::Registry,
        ops::vault::CredentialKind::Chat => CredentialKind::Chat,
        ops::vault::CredentialKind::Signing => CredentialKind::Signing,
    }
}

const fn kind_said(kind: CredentialKind) -> EntryKind {
    match kind {
        CredentialKind::ApiKey => EntryKind::ApiKey,
        CredentialKind::Bundle => EntryKind::Bundle,
        CredentialKind::Oauth => EntryKind::Oauth,
        CredentialKind::OauthClient => EntryKind::OauthClient,
        CredentialKind::Registry => EntryKind::Registry,
        CredentialKind::Chat => EntryKind::Chat,
        CredentialKind::Signing => EntryKind::Signing,
    }
}

/// What a kind of credential is called where a call names it.
pub(crate) const fn kind_word(kind: CredentialKind) -> &'static str {
    match kind {
        CredentialKind::ApiKey => "api_key",
        CredentialKind::Bundle => "bundle",
        CredentialKind::Oauth => "oauth",
        CredentialKind::OauthClient => "oauth_client",
        CredentialKind::Registry => "registry",
        CredentialKind::Chat => "chat",
        CredentialKind::Signing => "signing",
    }
}

/// The same as a card says it: the words the form of a credential has.
pub(crate) const fn kind_named(kind: CredentialKind) -> &'static str {
    match kind {
        CredentialKind::ApiKey => "API key",
        CredentialKind::Bundle => "Bundle of secrets for code",
        CredentialKind::Oauth => "Account you sign in to",
        CredentialKind::OauthClient => "Client at a provider, for everyone here",
        CredentialKind::Registry => "Registry login",
        CredentialKind::Chat => "Chat bot token",
        CredentialKind::Signing => "Signing secret",
    }
}

/// Where a credential stands, as its person is told, or none for one that
/// is not made yet: its person is at the provider's page.
const fn state_said(state: EntryState) -> Option<State> {
    match state {
        EntryState::Live => Some(State::Live),
        EntryState::Suspended => Some(State::Suspended),
        EntryState::Revoked => Some(State::Revoked),
        EntryState::Authorizing => None,
    }
}

/// A credential as a list says it, with its hosts and its place in a request
/// of where it goes.
fn listed(row: EntryRow) -> Option<Listed> {
    let (state, shareable) = (state_said(row.state)?, shares::shareable(&row));
    let hosts = row.destination.hosts.iter();
    Some(Listed {
        entry: row.id,
        revision: row.revision,
        name: row.name,
        kind: kind_said(row.kind),
        provider: row.provider,
        hosts: hosts.map(ToString::to_string).collect(),
        placement: row.placement,
        disclosable: row.disclosable,
        default: row.preferred,
        state,
        shareable,
    })
}

/// One page of the credentials in `held`, by their ids: whichever a page ends
/// with is where the next begins, whatever they are renamed to between the
/// two.
fn page(held: Vec<EntryRow>, after: Option<EntryId>) -> VaultListAnswer {
    let mut entries: Vec<_> = held.into_iter().filter_map(listed).collect();
    entries.retain(|row| after.is_none_or(|after| row.entry > after));
    entries.sort_by_key(|row| row.entry);
    let more = entries.len() > PAGE;
    entries.truncate(PAGE);
    VaultListAnswer::Entries { entries, more }
}

/// All that is known of a credential.
fn whole(row: EntryRow) -> Option<Entry> {
    let state = state_said(row.state)?;
    let client = row
        .oauth
        .zip(row.sign_in_url)
        .map(|(oauth, sign_in_url)| Client {
            id: oauth.client_id,
            sign_in_url,
            exchange_url: oauth.token_endpoint,
        });
    let is_asked = row.kind == CredentialKind::Oauth && grants::are_scopes(&row.scopes);
    let scopes = is_asked.then_some(row.scopes);
    Some(Entry {
        entry: row.id,
        revision: row.revision,
        name: row.name,
        kind: kind_said(row.kind),
        provider: row.provider,
        client,
        scopes,
        destination: Some(row.destination).filter(|it| !it.hosts.is_empty()),
        placement: row.placement,
        disclosable: row.disclosable,
        default: row.preferred,
        state,
    })
}

/// Fails where code may see what it never sees of a credential of `kind`, or
/// may not see what is for nothing else.
fn is_seen_as_its_kind(kind: CredentialKind, disclosable: bool) -> Result<(), Refusal> {
    let is_fit = match kind {
        CredentialKind::ApiKey => true,
        CredentialKind::Bundle => disclosable,
        CredentialKind::Oauth
        | CredentialKind::OauthClient
        | CredentialKind::Registry
        | CredentialKind::Chat
        | CredentialKind::Signing => !disclosable,
    };
    is_fit.then_some(()).ok_or(SHOWN_OR_NOT)
}

/// What a secret of these arguments is bound to. The binding is what the
/// call itself says: the teller opens the secret only if it was sealed for
/// exactly that, and its person signs for its digest.
fn binding(home: HomeId, athanor: AthanorId, args: &VaultPutArgs) -> Result<Binding, Refusal> {
    let kind = kind_of(args.kind);
    is_seen_as_its_kind(kind, args.disclosable)?;
    let is_kept = matches!(kind, CredentialKind::Bundle | CredentialKind::Signing);
    let destination = match &args.destination {
        None if is_kept => Destination::nowhere(),
        Some(destination) if !is_kept => destination.clone(),
        Some(_) | None => return Err(SENT_OR_NOT),
    };
    let is_client = kind == CredentialKind::OauthClient;
    let oauth = match &args.client {
        Some(client) if is_client && args.provider.is_some() => {
            grants::is_a_page(&client.sign_in_url)?;
            grants::trades_at(&destination, &client.exchange_url)?;
            Some(OauthBinding {
                token_endpoint: client.exchange_url.clone(),
                client_id: client.id.clone(),
            })
        }
        None if !is_client => None,
        Some(_) | None => return Err(CLIENT_UNSAID),
    };
    vault::is_placed(kind, args.placement.as_ref())?;
    Ok(Binding {
        home,
        athanor,
        entry: args.entry,
        revision: args.revision,
        kind,
        destination,
        placement: args.placement.clone(),
        disclosable: args.disclosable,
        oauth,
    })
}

/// Whether one of the two can stand in for the other: whatever asks for one
/// could be given either. One request can go with both, in the same place of
/// it, or code may be shown both, or both are this CYFR's client; and both say
/// the same of whose they are, or neither says it.
fn is_beside(one: &EntryRow, other: &EntryRow) -> bool {
    let both = |is: fn(&EntryRow) -> bool| is(one) && is(other);
    let are_sent = both(is_sent)
        && one.placement == other.placement
        && one.destination.meets(&other.destination);
    // Code asks for what it is shown by whose it is, or by its own name.
    let are_read = both(|row| is_read(row) && row.provider.is_some());
    let are_clients = both(|row| row.kind == CredentialKind::OauthClient);
    let provider = |row: &EntryRow| row.provider.as_ref().map(|it| it.to_ascii_lowercase());
    provider(one) == provider(other) && (are_sent || are_read || are_clients)
}

/// The credential `entry`, if it is one of `athanor`'s that it has.
fn own(rows: &Rows<'_, '_>, athanor: AthanorId, entry: EntryId) -> Result<EntryRow, Refusal> {
    let there = |row: &EntryRow| {
        row.athanor == athanor && matches!(row.state, EntryState::Live | EntryState::Suspended)
    };
    rows.entry(entry)?.filter(there).ok_or(NO_ENTRY)
}

/// What a secret may be used for, of what it is bound to: where it is sent,
/// and whether code may see it.
struct Bounds {
    destination: Destination,
    disclosable: bool,
}

/// What `row` is bound to once it is narrowed to `destination` and to
/// `disclosable`, each where it is said, or none where that is what it is
/// bound to already. Anything it may not do now is refused: that is entering
/// it again.
fn narrower(
    row: &EntryRow,
    destination: Option<&Destination>,
    disclosable: Option<bool>,
) -> Result<Option<Bounds>, Refusal> {
    let disclosable = disclosable.unwrap_or(row.disclosable);
    let is_less = destination.is_none_or(|to| to.is_within(&row.destination));
    if !is_less || disclosable && !row.disclosable {
        return Err(refusal(TellerRefusal::BindingWidened, false));
    }
    if disclosable != row.disclosable {
        is_seen_as_its_kind(row.kind, disclosable)?;
    }
    let destination = destination.filter(|to| !row.destination.is_within(to));
    let changes = destination.is_some() || disclosable != row.disclosable;
    Ok(changes.then(|| Bounds {
        destination: destination.unwrap_or(&row.destination).clone(),
        disclosable,
    }))
}

/// Whether a call narrows `entry`, a credential `athanor` has, by what it says
/// of `destination` and `disclosable`. Anyone else's is narrowed no more than
/// one that never was or has ended.
pub(crate) fn narrows(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    entry: EntryId,
    destination: Option<&Destination>,
    disclosable: Option<bool>,
) -> Result<bool, Refusal> {
    match own(rows, athanor, entry) {
        Ok(row) => Ok(matches!(
            narrower(&row, destination, disclosable),
            Ok(Some(_))
        )),
        Err(why) if why == NO_ENTRY => Ok(false),
        Err(why) => Err(why),
    }
}

/// The secret of `call`'s entry sealed again for no more than the call says,
/// as its next revision, or none where that is what it is bound to already.
async fn narrowed(
    core: &Arc<Core>,
    call: &Arc<Admitted<VaultUpdate>>,
) -> Result<Option<Held>, Refusal> {
    let looked = core.store.read({
        let (core, call) = (core.clone(), call.clone());
        move |tx| {
            let athanor = call.enter(tx)?.athanor();
            let (rows, args) = (core.rows(tx), call.args());
            let row = own(&rows, athanor, args.entry)?;
            let less = narrower(&row, args.destination.as_ref(), args.disclosable)?;
            let Some(less) = less else {
                return Ok::<_, Refusal>(None);
            };
            // A client that may no longer be sent where it is of use is none.
            if let (CredentialKind::OauthClient, Some(oauth)) = (row.kind, &row.oauth) {
                grants::trades_at(&less.destination, &oauth.token_endpoint)?;
            }
            let held = rows.envelope(row.id, row.revision)?;
            Ok(Some((held.ok_or(NO_ENTRY)?, less)))
        }
    });
    let Some((held, less)) = looked.await? else {
        return Ok(None);
    };
    let mut binding = held.binding.clone();
    binding.revision += 1;
    (binding.destination, binding.disclosable) = (less.destination, less.disclosable);
    let rewrapped = core
        .custody
        .rewrap(core.store.generation(), held, (*binding).clone());
    let envelope = rewrapped.await?;
    Ok(Some(Held { binding, envelope }))
}

/// Fails for what is stored in the place of an account: its tokens are the
/// teller's to seal, and its person connects it again. One whose person has
/// not come back from its provider is no account yet.
fn is_no_account(held: Option<&EntryRow>) -> Result<(), Refusal> {
    let made = held.filter(|row| row.state != EntryState::Authorizing);
    let is_one = made.is_some_and(|row| row.kind == CredentialKind::Oauth);
    (!is_one).then_some(()).ok_or(AN_ACCOUNT)
}

/// The arguments that are a credential's id, of each operation that shows its
/// person one before they answer. Whatever else reads like an id is what it
/// says, and no credential.
const CREDENTIALS: [(&str, &[&str]); 8] = [
    ("channel.pair", &["bot", "opened_with", "signed_with"]),
    ("registry.add", &["entry"]),
    ("system.reenable", &["item"]),
    ("vault.authorize", &["entry"]),
    ("vault.put", &["entry"]),
    ("vault.revoke", &["entry"]),
    ("vault.update", &["entry"]),
    ("webhook.create", &["signed_with"]),
];

/// The credentials a call of `decl` names, each called as its person calls it:
/// by the name this very call gives it, or the one it has in `athanor`'s
/// vault.
pub(crate) fn called(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Kept<Called> {
    let text = |arg: &str| asked.get(arg).and_then(json::Value::as_text);
    let on = decl.resource.as_ref().map(|of| of.arg);
    let of = CREDENTIALS
        .iter()
        .find(|(name, _)| *name == decl.name.as_str());
    let mut called = Called::new();
    for &arg in of.into_iter().flat_map(|(_, args)| *args) {
        let Some(id) = text(arg).and_then(|id| EntryId::parse(id).ok()) else {
            continue;
        };
        let given = text("name").filter(|_| on == Some(arg));
        let name = match given {
            Some(given) => Some(given.to_owned()),
            None => {
                let held = rows.entry(id)?.filter(|row| row.athanor == athanor);
                held.map(|row| row.name)
            }
        };
        called.extend(name.map(|name| (arg, Says::NameAndId(quoted(&name)))));
    }
    called.extend(plainly(decl, asked));
    Ok(called)
}

/// What a card of `decl` says of the credential it stores in words, where its
/// argument is one of the wire's, or is empty and means something: its kind,
/// and any path.
pub(crate) fn plainly(decl: &OpDecl, asked: Arguments<'_>) -> Called {
    if ![VaultPut::NAME, VaultAuthorize::NAME].contains(&decl.name) {
        return Called::new();
    }
    let kind = asked.get("kind").and_then(json::Value::as_text);
    let kind = KINDS.into_iter().find(|it| Some(kind_word(*it)) == kind);
    let to = asked.get("destination").map(json::write);
    let to = to.and_then(|to| serde_json::from_str::<Destination>(&to).ok());
    let kind = kind.map(|it| ("kind", Says::Name(kind_named(it).to_owned())));
    let paths = to.map(|to| ("destination.paths", Says::Each(paths_said(&to))));
    kind.into_iter().chain(paths).collect()
}

const KINDS: [CredentialKind; 7] = [
    CredentialKind::ApiKey,
    CredentialKind::Bundle,
    CredentialKind::Oauth,
    CredentialKind::OauthClient,
    CredentialKind::Registry,
    CredentialKind::Chat,
    CredentialKind::Signing,
];

/// The paths a credential that is bound to `to` goes to, as its card says them:
/// each as it is matched, however it was spelled, and all of them as soon as
/// one lets every path through.
pub(crate) fn paths_said(to: &Destination) -> Vec<String> {
    if to.has_every_path() {
        return vec!["Every path".to_owned()];
    }
    to.paths.iter().map(ToString::to_string).collect()
}

/// The name of what a card says of a client alone: that it serves everyone.
pub(crate) const SERVES: &str = "serves";
/// What a confirmation calls the digest of what a secret is bound to, and what
/// its person is told that is.
pub(crate) const BINDING: &str = "binding";
pub(crate) const BOUND: &str = "Fingerprint of the limits sealed with this secret";

/// A call's arguments as its operation has them.
pub(crate) fn read<Args: DeserializeOwned>(asked: Arguments<'_>) -> Result<Args, Refusal> {
    let written = json::write(&json::Value::Object(asked.0.clone()));
    serde_json::from_str(&written)
        .map_err(|_| crate::cards::unshowable(&Unconfirmable::PreviewMismatch))
}

/// Who can read what is stored under `bound`, and what they can do with it.
const fn read_by(bound: &Binding) -> &'static str {
    match (bound.kind, bound.disclosable) {
        (CredentialKind::Bundle, _) => {
            "Code that you allow on a card, which can send it anywhere it may reach. CYFR sends it nowhere itself."
        }
        (_, true) => {
            "Code that you allow on a card, which can send it anywhere it may reach. The addresses here hold for CYFR alone."
        }
        (CredentialKind::Signing, false) => {
            "Nobody. CYFR compares signatures with it, and sends it nowhere."
        }
        (_, false) => "Nobody. CYFR sends it to the addresses here and nowhere else.",
    }
}

/// What a confirmation of `decl` shows beside the arguments it labels: for a
/// credential, who can read it and whom it serves, and the digest of what its
/// secret is bound to, so that what its person signs, what they saw and what
/// is kept are one.
pub(crate) fn shown_too(
    core: &Core,
    found: &Found,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<Vec<Also>, Refusal> {
    if decl.name != VaultPut::NAME {
        return Ok(Vec::new());
    }
    let args: VaultPutArgs = read(asked)?;
    // Nobody is asked to sign for what is refused however it is signed.
    let bound = binding(core.store.home(), found.athanor, &args);
    let bound = bound.map_err(|why| why.at(Stage::Fresh))?;
    let digest = bound.digest();
    let digest = digest.map_err(|_| crate::cards::unshowable(&Unconfirmable::PreviewMismatch))?;
    let mut shown = vec![Also::says("read_by", "Who can read it", read_by(&bound))];
    if bound.kind == CredentialKind::OauthClient {
        let everyone = "Everyone in this CYFR connects their accounts at this provider with it.";
        shown.push(Also::says(SERVES, "Whom it serves", everyone));
    }
    shown.push(Also::says(BINDING, BOUND, digest.to_string()));
    Ok(shown)
}

/// What a confirmation of `decl` shows of the credential whose place is taken
/// by the one that is stored, if it takes any. Any other operation shows
/// nothing of this.
pub(crate) fn replacing<'x>(
    core: &Core,
    tx: &impl Tx<'x>,
    basis: &Basis,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<Stands, Refusal> {
    if decl.name != VaultPut::NAME {
        return Ok(Stands::default());
    }
    let args: VaultPutArgs = read(asked)?;
    let own = core.enter(tx, basis).map_err(|why| why.at(Stage::Fresh))?;
    let bound = binding(core.store.home(), own.athanor(), &args);
    let bound = bound.map_err(|why| why.at(Stage::Fresh))?;
    let rows = core.rows(tx);
    let (held, now) = stored(&rows, &args, &bound)?;
    let taken = stored_instead(core, &rows, &tx.read_athanor(&own), held.as_ref(), &now);
    taken.map_err(|why| why.at(Stage::Fresh))
}

/// What stands under the entry of `args` now, if anything does, and what will
/// once its secret is stored as `bound`.
fn stored(
    rows: &Rows<'_, '_>,
    args: &VaultPutArgs,
    bound: &Binding,
) -> Result<(Option<EntryRow>, EntryRow), Refusal> {
    let held = rows.entry(args.entry)?;
    let mut row = EntryRow {
        id: bound.entry,
        athanor: bound.athanor,
        name: args.name.clone(),
        kind: bound.kind,
        provider: args.provider.clone(),
        destination: bound.destination.clone(),
        placement: bound.placement.clone(),
        disclosable: bound.disclosable,
        preferred: false,
        state: EntryState::Live,
        revision: bound.revision,
        entered: bound.revision,
        oauth: bound.oauth.clone(),
        sign_in_url: args.client.as_ref().map(|it| it.sign_in_url.clone()),
        scopes: Vec::new(),
        expires_at: None,
        grant: None,
    };
    if let Some(held) = &held {
        row.preferred = stays_first(rows, held, &row)?;
    }
    Ok((held, row))
}

/// Fails where `athanor` may not store what `args` say as the rows stand.
fn may_store(rows: &Rows<'_, '_>, athanor: AthanorId, args: &VaultPutArgs) -> Result<(), Refusal> {
    let held = rows.entry(args.entry)?;
    vault::next(held.as_ref(), athanor, args.revision)?;
    is_no_account(held.as_ref())?;
    vault::free(rows, athanor, args.entry, &args.name)?;
    // A client serves everyone.
    let is_client = kind_of(args.kind) == CredentialKind::OauthClient;
    if is_client && !grants::administers(rows, athanor)? {
        return Err(NOT_AN_ADMINISTRATORS);
    }
    Ok(())
}

/// Fails for a call of `decl` that the vault refuses as it stands: nobody is
/// asked to sign for it. Any other operation is none of this.
pub(crate) fn may_be_entered(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<(), Refusal> {
    let may = if decl.name == VaultPut::NAME {
        may_store(rows, athanor, &read(asked)?)
    } else {
        Ok(())
    };
    may.map_err(|why| why.at(Stage::Fresh))
}

impl VaultHandlers for Sanctum {
    fn authorize(
        &self,
        call: Admitted<VaultAuthorize>,
    ) -> BoxFuture<'_, Result<VaultAuthorizeAnswer, Refusal>> {
        Box::pin(grants::begin(self.core.clone(), call))
    }

    fn list(&self, call: Admitted<VaultList>) -> BoxFuture<'_, Result<VaultListAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let athanor = call.enter(tx)?.athanor();
            let (rows, args) = (core.rows(tx), call.args());
            if let Some(entry) = args.entry {
                let held = rows.entry(entry)?.filter(|row| row.athanor == athanor);
                let entry = held.and_then(whole).ok_or(NO_ENTRY)?;
                return Ok(VaultListAnswer::Entry { entry });
            }
            Ok(page(rows.entries(athanor)?, args.after))
        }))
    }

    fn providers(
        &self,
        call: Admitted<VaultProviders>,
    ) -> BoxFuture<'_, Result<VaultProvidersAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            drop(call.enter(tx)?);
            let after = call.args().after.as_ref();
            let after = after.map(|it| it.to_ascii_lowercase());
            let mut held = grants::providers(&core.rows(tx))?;
            held.retain(|name, _| Some(name) > after.as_ref());
            let more = held.len() > PAGE;
            let providers = held.into_values().take(PAGE);
            Ok(VaultProvidersAnswer::Providers {
                providers: providers
                    .map(|provider| ProviderHere { provider })
                    .collect(),
                more,
            })
        }))
    }

    fn revoke(
        &self,
        call: Admitted<VaultRevoke>,
    ) -> BoxFuture<'_, Result<VaultRevokeAnswer, Refusal>> {
        let vault = self.vault();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            let grant = call.enter(tx)?;
            let entry = call.args().entry;
            vault.revoke(tx, &grant, entry)?;
            Ok(VaultRevokeAnswer::Revoked { entry })
        }))
    }

    fn update(
        &self,
        call: Admitted<VaultUpdate>,
    ) -> BoxFuture<'_, Result<VaultUpdateAnswer, Refusal>> {
        Box::pin(async move {
            let (core, call) = (self.core.clone(), Arc::new(call));
            let (args, lane) = (call.args(), call.lane());
            // An account is not renewed while its secret is sealed again.
            let turn = core.renewals.of(args.entry);
            let is_bound = args.destination.is_some() || args.disclosable.is_some();
            let (_turn, sealed) = if is_bound {
                let turn = turn.lock().await;
                (Some(turn), narrowed(&core, &call).await?)
            } else {
                (None, None)
            };
            let updated = core.store.write(lane, {
                let (core, call) = (core.clone(), call.clone());
                move |tx| {
                    let athanor = call.enter(tx)?.athanor();
                    let (rows, args) = (core.rows_mut(tx), call.args());
                    let was = own(&rows, athanor, args.entry)?;
                    let mut row = was.clone();
                    if let Some(name) = &args.name {
                        vault::free(&rows, athanor, row.id, name)?;
                        vault::make_room(&rows, athanor, row.id, name, tx.now().0)?;
                        row.name.clone_from(name);
                    }
                    if let Some(preferred) = args.default {
                        row.preferred = preferred;
                    }
                    if let Some(sealed) = &sealed {
                        vault::next(Some(&was), athanor, sealed.binding.revision)?;
                        row.revision = sealed.binding.revision;
                        row.entered = row.revision;
                        row.destination.clone_from(&sealed.binding.destination);
                        row.disclosable = sealed.binding.disclosable;
                        // Whoever is at its provider's page asked for what it
                        // was bound to before.
                        row.grant = None;
                    } else {
                        // It was that already, and has to be so still.
                        let less = narrower(&was, args.destination.as_ref(), args.disclosable);
                        if !matches!(less, Ok(None)) {
                            return Err(NOT_NEXT);
                        }
                    }
                    // Beside where it goes from here on, and nowhere it went.
                    if row.preferred && !was.preferred {
                        prefer(&rows, &row)?;
                    }
                    if row != was {
                        rows.set_entry(&row)?;
                        if let Some(sealed) = &sealed {
                            vault::keep(&rows, sealed)?;
                        }
                        shares::replaced(&rows, &was, &row)?;
                        rows.signal(VAULT);
                    }
                    Ok(VaultUpdateAnswer::Updated {
                        entry: row.id,
                        revision: row.revision,
                    })
                }
            });
            updated.await
        })
    }

    fn intake(
        &self,
        call: Admitted<VaultIntake>,
    ) -> BoxFuture<'_, Result<VaultIntakeAnswer, Refusal>> {
        Box::pin(async move {
            let store = &self.core.store;
            let entered = store.read(move |tx| Ok::<_, Refusal>(call.enter(tx)?.athanor()));
            let athanor = entered.await?;
            // Asked each time and never raised: the key it answers is the
            // one the teller opens with now.
            let floor = self.core.custody.hello(store.home(), None).await?;
            Ok(VaultIntakeAnswer::Intake {
                athanor,
                home: store.home(),
                kid: floor.intake.kid,
                public_key: floor.intake.public_key,
            })
        })
    }

    fn put(&self, call: Admitted<VaultPut>) -> BoxFuture<'_, Result<VaultPutAnswer, Refusal>> {
        Box::pin(async move {
            let (core, store) = (self.core.clone(), &self.core.store);
            let call = Arc::new(call);
            // The teller is asked to open nothing for a caller whose right
            // has ended, or for a change the rows refuse as they stand.
            let athanor = store.read({
                let (core, call) = (core.clone(), call.clone());
                move |tx| {
                    let athanor = call.enter(tx)?.athanor();
                    may_store(&core.rows(tx), athanor, call.args())?;
                    Ok::<_, Refusal>(athanor)
                }
            });
            let args = call.args();
            // The binding is what the call itself says. The teller opens
            // the secret only if it was sealed for exactly that.
            let binding = binding(store.home(), athanor.await?, args)?;
            let sealed = Sealed {
                kid: args.sealed.kid.clone(),
                enc: args.sealed.enc.clone(),
                ciphertext: args.sealed.ciphertext.clone(),
            };
            let custody = &self.core.custody;
            let envelope = custody.seal(store.generation(), binding.clone(), sealed);
            let envelope = envelope.await?;
            let stored = store.write(Lane::Normal, move |tx| {
                let grant = call.enter(tx)?;
                let rows = core.rows_mut(tx);
                let args = call.args();
                may_store(&rows, grant.athanor(), args)?;
                // Everything that could refuse the change has. The signature
                // is used up in the commit that makes it.
                let signed = call.consume_confirmation(tx)?;
                let (held, row) = stored(&rows, args, &binding)?;
                // It takes the place of what its person was shown it does.
                let own = tx.read_athanor(&grant);
                let instead = stored_instead(&core, &rows, &own, held.as_ref(), &row)?;
                signed.holds_for(&instead)?;
                let now = tx.now().0;
                vault::make_room(&rows, grant.athanor(), args.entry, &args.name, now)?;
                if let Some(held) = &held {
                    rows.set_entry(&row)?;
                    shares::replaced(&rows, held, &row)?;
                    gives_instead((&core, &own), &rows, held, &row)?;
                } else {
                    rows.add_entry(&row)?;
                }
                let binding = Box::new(binding);
                vault::keep(&rows, &Held { binding, envelope })?;
                rows.signal(VAULT);
                Ok(VaultPutAnswer::Stored {
                    entry: row.id,
                    revision: row.revision,
                })
            });
            stored.await
        })
    }

    fn put_repeat(&self, call: Repeat<VaultPut>) -> BoxFuture<'_, Result<VaultPutAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let athanor = call.read(tx).map(|rows| arca::ScopedRead::scope(&rows))?;
            let (entry, revision) = (call.args().entry, call.args().revision);
            let rows = core.rows(tx);
            // Its row outlives what was sealed. An account at a provider was
            // stored by no call of this.
            let stored = rows.entry(entry)?.is_some_and(|row| {
                prima::ScopeId::Athanor(row.athanor) == athanor
                    && row.kind != CredentialKind::Oauth
                    && row.revision >= revision
            });
            stored
                .then_some(VaultPutAnswer::Stored { entry, revision })
                .ok_or(Repeat::<VaultPut>::unanswerable())
        }))
    }
}

/// Whether `now` is offered first once it takes the place of `held`: that was,
/// and can stand in for `now`, and `now` takes that from no other.
pub(crate) fn stays_first(
    rows: &Rows<'_, '_>,
    held: &EntryRow,
    now: &EntryRow,
) -> Result<bool, Refusal> {
    Ok(held.preferred && is_beside(held, now) && preferred_beside(rows, now)?.is_empty())
}

/// The other credentials beside `row` that are offered first.
fn preferred_beside(rows: &Rows<'_, '_>, row: &EntryRow) -> Result<Vec<EntryRow>, Refusal> {
    let mut others = rows.entries(row.athanor)?;
    others.retain(|it| it.id != row.id && it.preferred && is_beside(it, row));
    Ok(others)
}

/// Has `row` be the one credential offered first of those beside it.
fn prefer(rows: &RowsMut<'_, '_>, row: &EntryRow) -> Result<(), Refusal> {
    for mut other in preferred_beside(rows, row)? {
        other.preferred = false;
        rows.set_entry(&other)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use prima::dest::{HostPattern, Method, Scheme};
    use prima::placement::Placement;

    use super::*;
    use crate::ops::ShareCreate;

    fn row(number: u8, state: EntryState) -> EntryRow {
        EntryRow {
            id: EntryId::mint(u64::from(number), [number; 10]),
            athanor: AthanorId::mint(1, [1; 10]),
            // Names go the other way from ids.
            name: format!("Key {}", 200 - number),
            kind: CredentialKind::ApiKey,
            provider: None,
            destination: prima::dest::Destination {
                hosts: vec![HostPattern::parse("api.example.com").unwrap()],
                scheme: Scheme::Https,
                port: 443,
                methods: vec![Method::Post],
                paths: Vec::new(),
            },
            placement: Some(Placement::declared("authorization: Bearer {}")),
            disclosable: false,
            preferred: false,
            state,
            revision: 1,
            entered: 1,
            oauth: None,
            sign_in_url: None,
            scopes: Vec::new(),
            expires_at: None,
            grant: None,
        }
    }

    /// Every credential is on one page and no page is longer than it may be.
    /// One that waits for its person's return is on none.
    #[test]
    fn a_list_goes_on_where_its_last_page_ended() {
        let mut held: Vec<_> = (1..=65).rev().map(|n| row(n, EntryState::Live)).collect();
        held.push(row(70, EntryState::Authorizing));
        let (mut after, mut seen, mut pages) = (None, Vec::new(), Vec::new());
        loop {
            let VaultListAnswer::Entries { entries, more } = page(held.clone(), after) else {
                panic!("a list was asked for");
            };
            pages.push(entries.len());
            seen.extend(entries.iter().map(|row| row.entry));
            after = seen.last().copied();
            if !more {
                break;
            }
        }
        assert_eq!(pages, [32, 32, 1]);
        let all: Vec<_> = (1..=65).map(|n| row(n, EntryState::Live).id).collect();
        assert_eq!(seen, all);
    }

    /// Every argument that the catalog types as a credential's id is among
    /// `CREDENTIALS`, and nothing else is: its examples have one there. A list
    /// is a read, which asks its person nothing, and the card of a share calls
    /// its credential as `lent` does.
    #[test]
    fn an_argument_is_a_credentials_where_the_catalog_types_it_so() {
        let folder = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../contracts/generated/conformance"
        );
        let mut typed = BTreeSet::new();
        for file in std::fs::read_dir(folder).unwrap() {
            let text = std::fs::read_to_string(file.unwrap().path()).unwrap();
            let family: serde_json::Value = serde_json::from_str(&text).unwrap();
            for (name, operation) in family["operations"].as_object().unwrap() {
                let calls = operation["calls"].as_array().unwrap().iter();
                let args = calls.filter_map(|call| call["args"].as_object()).flatten();
                let ids = args.filter(|(_, value)| {
                    let text = value.as_str();
                    text.is_some_and(|text| EntryId::parse(text).is_ok())
                });
                typed.extend(ids.map(|(arg, _)| (name.clone(), arg.clone())));
            }
        }
        let elsewhere = [VaultList::NAME, ShareCreate::NAME];
        typed.retain(|(name, _)| elsewhere.iter().all(|it| name != it.as_str()));
        // One of several things, a credential among them, by an id of its own.
        typed.insert(("system.reenable".to_owned(), "item".to_owned()));
        let named = CREDENTIALS.iter().flat_map(|(name, args)| {
            let args = args.iter();
            args.map(|arg| ((*name).to_owned(), (*arg).to_owned()))
        });
        assert_eq!(typed, named.collect());
    }
}
