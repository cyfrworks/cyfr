// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the card of a credential that takes another's place says of the one
//! that stands there now, and of whatever has that. The commit asks the same
//! of the rows as they are by then, and is refused where the card said
//! anything else.

use std::collections::BTreeSet;
use std::fmt::Display;

use arca::AthanorRead;
use prima::confirm::{Detail, MAX_ITEMS};
use prima::digest::Digest;
use prima::teller::CredentialKind;
use prima::words::shortened;
use prima::{Class, Reason, Refusal};

use crate::Core;
use crate::authority::StandingKind;
use crate::called::quoted;
use crate::cards::Also;
use crate::channels;
use crate::deck::{self, Goes, Instead, MAX_VALUE_CHARS, Stands, UNSHOWN, inert};
use crate::grants;
use crate::handlers::{kind_named, paths_said};
use crate::rows::{ChannelRow, EntryRow, EntryState, StandingState};
use crate::shares;
use crate::tables::Rows;

/// What the secret that is stored in a credential's place does to it.
const REPLACED: &str = "CYFR no longer uses the old one once this is done.";
/// The same of one that code may read: what it read is not CYFR's to take back.
const WAS_READ: &str = "CYFR no longer uses the old one once this is done. Reagents and programs \
     that read it may still have it. Revoke it where you got it, too.";
/// What an account that is connected again does to it.
const STAYS: &str = "It stays as it is until you have signed in.";

pub(crate) const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("too_many_have_it"),
    "More tool servers and programs use this credential than a card can name. Remove some, or \
     give them another credential first.",
);

/// One detail of a credential: each thing that is so of it, as it is kept, and
/// what is said where nothing is.
struct Was {
    name: &'static str,
    label: &'static str,
    items: Vec<String>,
    none: &'static str,
}

impl Was {
    fn of<T: Display>(
        name: &'static str,
        label: &'static str,
        items: impl IntoIterator<Item = T>,
    ) -> Self {
        let items = items.into_iter().map(|item| item.to_string()).collect();
        let none = "None";
        Self {
            name,
            label,
            items,
            none,
        }
    }

    fn shown(self) -> Also {
        let mut items: Vec<_> = self.items.iter().map(|item| inert(item)).collect();
        let value = match items.len() {
            0 => Detail::Text(self.none.to_owned()),
            1 => Detail::Text(items.remove(0)),
            _ => Detail::List(items),
        };
        Also {
            name: self.name,
            label: self.label,
            value,
        }
    }
}

/// All that is known of `row` beside its name, each detail as what was so
/// until now.
fn known(row: &EntryRow) -> [Was; 13] {
    let (to, oauth) = (&row.destination, row.oauth.as_ref());
    let is_sent = !to.hosts.is_empty();
    let mut scopes = row.scopes.clone();
    scopes.sort();
    if !grants::are_scopes(&scopes) {
        scopes = vec![format!(
            "{} permissions, more than fit on a card",
            scopes.len()
        )];
    }
    let paths = if is_sent { paths_said(to) } else { Vec::new() };
    let held_back = "Suspended since the restore. This puts it back in use.";
    [
        Was::of(
            "was_held_back",
            "Until now: state",
            (row.state == EntryState::Suspended).then_some(held_back),
        ),
        Was::of("was_kind", "Until now: kind", [kind_named(row.kind)]),
        Was::of("was_provider", "Until now: provider", &row.provider),
        Was::of(
            "was_client",
            "Until now: client ID",
            oauth.map(|it| &it.client_id),
        ),
        Was::of(
            "was_sign_in_url",
            "Until now: sign-in address",
            &row.sign_in_url,
        ),
        Was::of(
            "was_exchange_url",
            "Until now: token address",
            oauth.map(|it| &it.token_endpoint),
        ),
        Was {
            none: "Nowhere",
            ..Was::of("was_hosts", "Until now: CYFR sent it only to", &to.hosts)
        },
        Was::of(
            "was_port",
            "Until now: protocol and port",
            is_sent.then(|| format!("{}, {}", to.scheme.word(), to.port)),
        ),
        Was::of(
            "was_methods",
            "Until now: request methods",
            to.methods.iter().map(|method| method.word()),
        ),
        Was::of(
            "was_paths",
            "Until now: paths, and everything below them",
            paths,
        ),
        Was {
            none: "Not sent in any request",
            ..Was::of(
                "was_placement",
                "Until now: sent as, with {} for the credential",
                &row.placement,
            )
        },
        Was::of("was_scopes", "Until now: access granted", scopes),
        Was::of(
            "was_seen",
            "Until now: reagents and programs could read it",
            [if row.disclosable { "Yes" } else { "No" }],
        ),
    ]
}

/// What comes of a way that something has a credential, and what a card calls
/// that.
const WAYS: [(Goes, &str, &str); 3] = [
    (Goes::On, "was_had_by", "Keeps working with the new one"),
    (
        Goes::Where,
        "was_had_where",
        "Keeps working only where the new one may be sent",
    ),
    (Goes::No, "was_had", "Stops until you set it up again"),
];

/// Whether `it` is what a card says of those that have the credential.
pub(crate) fn is_of_holders(it: &Also) -> bool {
    WAYS.iter().any(|(_, name, _)| *name == it.name)
}

/// The webhooks and chats that go by `held`, each as its person knows it, and
/// what becomes of it once `now` stands there. They name the credential itself,
/// and so have whatever stands there: what signs whatever is sent to them, or a
/// token that a chat's bridge can use. One goes on where all that it goes by
/// serves it then, and stops where that did until now. One that has ended has
/// nothing, and of one that lacks something else either way nothing changes.
fn acting_by(
    core: &Core,
    rows: &Rows<'_, '_>,
    own: &AthanorRead<'_, '_>,
    held: &EntryRow,
    now: &EntryRow,
) -> Result<Vec<(String, Goes)>, Refusal> {
    let mut acting = Vec::new();
    for standing in rows.standings_of(held.athanor)? {
        if standing.state == StandingState::Revoked {
            continue;
        }
        let channel = rows.channel(standing.id)?;
        let bridged = channel.as_ref().and_then(ChannelRow::bridged);
        let goes_with = |it: &EntryRow| match bridged {
            Some(chat) => channels::goes_with(&core.chats, rows, (chat, standing.signing), it),
            None => Ok((standing.signing == Some(it.id)).then(|| channels::signs(it))),
        };
        let goes = match (goes_with(held)?, goes_with(now)?) {
            (_, Some(true)) => Goes::On,
            (Some(true), _) => Goes::No,
            _ => continue,
        };
        let what = match (bridged, standing.kind) {
            (Some(chat), _) => format!("{} chat", chat.platform.name()),
            (None, StandingKind::Webhook) => match core.definitions.called(own, standing.id)? {
                Some(title) => format!("Webhook {}", quoted(&title)),
                None => "Webhook".to_owned(),
            },
            // Nothing signed is sent to any of these.
            (None, StandingKind::Channel | StandingKind::Schedule | StandingKind::Feed) => continue,
        };
        acting.push((format!("{what} ({})", standing.id), goes));
    }
    Ok(acting)
}

/// What becomes of the tool servers and programs that have `held` once `now`
/// stands there: each way one has it is said by itself, under what comes of
/// that way, as the commit decides each by itself (`deck::gives_instead`). Beside that,
/// which those are, as their person signed for each: the signature is for no other.
fn had_by(
    by: (&Core, &AthanorRead<'_, '_>),
    rows: &Rows<'_, '_>,
    held: &EntryRow,
    now: &EntryRow,
) -> Result<(Vec<Was>, Digest), Refusal> {
    let given = deck::given_of(by, rows, held, now)?;
    let each: BTreeSet<_> = given.iter().map(|it| &it.answer.definition).collect();
    let mut had = Vec::new();
    for (goes, name, label) in WAYS {
        let ways = given.iter().filter(|it| it.goes == goes);
        let ways: BTreeSet<_> = ways
            .flat_map(Instead::says)
            .map(|said| shortened(&said, MAX_VALUE_CHARS))
            .collect();
        if each.len() > MAX_ITEMS || ways.len() > MAX_ITEMS {
            return Err(TOO_MANY);
        }
        if !ways.is_empty() {
            had.push(Was::of(name, label, ways));
        }
    }
    let whose: BTreeSet<_> = given.iter().map(Instead::whose).collect();
    let whose = serde_json::to_string(&whose).map_err(|_| UNSHOWN)?;
    Ok((had, Digest::of(whose.as_bytes())))
}

/// How many characters of the names of webhooks and chats a card has room for,
/// beside all else it may say. How many more there are is said.
const ROOM_FOR_ACTING: usize = 2_048;

/// The same of webhooks and chats, by what becomes of them.
const ACTS: [(Goes, &str, &str); 2] = [
    (
        Goes::On,
        "was_acting_on",
        "Webhooks and chats that keep working",
    ),
    (
        Goes::No,
        "was_acting",
        "Webhooks and chats that stop until you set them up again",
    ),
];

/// Everything that goes by the credential, under what becomes of it. They are
/// given nothing by the signature, so none is refused for how many there are.
fn acts(mut acting: Vec<(String, Goes)>) -> Vec<Was> {
    // By what each is called, however its id reads.
    acting.sort_by(|(one, _), (other, _)| one.cmp(other));
    let each = ACTS.into_iter().map(|(goes, name, label)| {
        let of_it = acting.iter().filter(|(_, it)| *it == goes);
        Was::of(name, label, of_it.map(|(named, _)| named))
    });
    each.filter(|was| !was.items.is_empty()).collect()
}

/// `was` with as many of its items as there is room for, and how many more it
/// has.
fn in_room(was: Was) -> Also {
    let mut shown = deck::in_room(&was.items, ROOM_FOR_ACTING);
    let value = match shown.len() {
        1 => Detail::Text(shown.remove(0)),
        _ => Detail::List(shown),
    };
    Also {
        name: was.name,
        label: was.label,
        value,
    }
}

/// How many accounts were connected through the client `held` and can be
/// renewed through none once `now` stands there: an account is renewed through
/// a client of the same ID that trades at the same address.
fn cut_off(rows: &Rows<'_, '_>, held: &EntryRow, now: &EntryRow) -> Result<usize, Refusal> {
    let was = held.oauth.as_ref();
    let is_client = held.kind == CredentialKind::OauthClient;
    if !is_client || was == now.oauth.as_ref() && now.kind == held.kind {
        return Ok(0);
    }
    for other in rows.clients()? {
        let same = other.id != held.id && other.oauth.as_ref() == was;
        if same && grants::administers(rows, other.athanor)? {
            return Ok(0);
        }
    }
    let accounts = rows.accounts()?.into_iter();
    Ok(accounts.filter(|it| it.oauth.as_ref() == was).count())
}

/// What a card says of `held`, the credential whose place the secret that is
/// stored as `now` takes, if it takes any.
pub(crate) fn stored_instead(
    core: &Core,
    rows: &Rows<'_, '_>,
    own: &AthanorRead<'_, '_>,
    held: Option<&EntryRow>,
    now: &EntryRow,
) -> Result<Stands, Refusal> {
    // One whose person has not come back from its provider is none yet.
    let Some(held) = held.filter(|row| row.state != EntryState::Authorizing) else {
        return Ok(Stands::default());
    };
    let acting = acting_by(core, rows, own, held, now)?;
    let fate = if held.disclosable { WAS_READ } else { REPLACED };
    instead((core, own), rows, held, now, (fate, acting))
}

/// The same of the account `held`, which is connected again as `now`. No
/// account signs anything, and no chat goes by one.
pub(crate) fn connected_instead(
    by: (&Core, &AthanorRead<'_, '_>),
    rows: &Rows<'_, '_>,
    held: Option<&EntryRow>,
    now: &EntryRow,
) -> Result<Stands, Refusal> {
    let Some(held) = held.filter(|row| row.state != EntryState::Authorizing) else {
        return Ok(Stands::default());
    };
    instead(by, rows, held, now, (STAYS, Vec::new()))
}

/// What `held` is called and what becomes of it (`fate`), each thing of it that
/// will be otherwise, and what becomes of whatever has it.
fn instead(
    by: (&Core, &AthanorRead<'_, '_>),
    rows: &Rows<'_, '_>,
    held: &EntryRow,
    now: &EntryRow,
    (fate, acting): (&str, Vec<(String, Goes)>),
) -> Result<Stands, Refusal> {
    let both = known(held).into_iter().zip(known(now));
    let mut was: Vec<_> = both
        .filter_map(|(was, will)| (was.items != will.items).then_some(was))
        .collect();
    if held.preferred && !now.preferred {
        let no_more = "It is the default now, and no longer is once this is done.";
        was.push(Was::of("was_first", "Default", [no_more]));
    }
    if let Some(go_on) = shares::go_on_with(rows, held, now)? {
        let then = match go_on {
            true => "They stay. The people you share it with can use the new one too.",
            false => "All of them end once this is done.",
        };
        was.push(Was::of("was_shared", "Your shares of it", [then]));
    }
    let (had, whose) = had_by(by, rows, held, now)?;
    was.extend(had);
    let through = match cut_off(rows, held, now)? {
        0 => None,
        1 => Some("1. It has to be connected again.".to_owned()),
        many => Some(format!("{many}. Each has to be connected again.")),
    };
    if let Some(through) = through {
        let label = "Accounts connected through it";
        was.push(Was::of("was_through", label, [through]));
    }
    // What is shown leaves out what nobody would see: it is held to as kept.
    let acting = acts(acting);
    let each = was.iter().chain(&acting);
    let kept: Vec<_> = each.map(|it| (it.name, it.items.clone())).collect();
    let of = format!("{}. {fate}", quoted(&held.name));
    let mut shown = vec![Also::says("was_called", "Replaces", of)];
    shown.extend(was.into_iter().map(Was::shown));
    shown.extend(acting.into_iter().map(in_room));
    Stands::of(shown, &(held.id, &held.name, kept, whose))
}
