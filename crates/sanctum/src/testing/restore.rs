// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home with something of every kind in it, for a restore to take from.
//! Each row is written as it stands, and nothing decided that it may be.

use prima::chat::Platform;
use prima::identity::State;
use prima::link::PeerKey;
use prima::teller::OauthBinding;
use prima::{FrameId, json};

use super::*;
use crate::authority::StandingKind;
use crate::frames::FrameBinding;
use crate::ops::system::Verdict;
use crate::rows::{
    AnswerRow, AskedGrant, AthanorRow, Audience, Bridged, CardEvent, CardKind, CardRow, CardState,
    Carried, ChannelRow, DeviceRow, DeviceState, DisclosureRow, Door, DoorRow, EntryRow,
    EntryState, FrameRow, Kept, LinkPeerRow, PendingCode, PendingGrant, PersonRow, RateRow,
    SeatRow, SessionRow, SettingsRow, SetupRow, ShareRow, ShareUse, SharedThreadRow, StandingRow,
    Subject, ThreadKind, ThreadState,
};
use crate::tables::RowsMut;

/// The first stage of `sanctum`'s own home, under it: a restore takes away
/// what this very opening admitted, which no home's does.
pub fn beneath(sanctum: &Sanctum) -> Foundation {
    Foundation {
        store: sanctum.core.store.clone(),
        cap: sanctum.core.cap.clone(),
    }
}

/// Who and what `fill` made that a test asks for by name.
#[derive(Debug, Clone, Copy)]
pub struct Filled {
    pub administrator: PersonId,
    /// The account it was given.
    pub other: PersonId,
    /// Let in, and has nothing.
    pub idle: PersonId,
    /// Let in no more, with a schedule that was suspended for it.
    pub denied: PersonId,
    /// Where the administrator and the other sit.
    pub thread: SharedThreadId,
    /// The administrator's schedule and webhook, which act.
    pub schedule: StandingId,
    pub webhook: StandingId,
    pub feed: StandingId,
    pub denied_schedule: StandingId,
}

fn digest(of: &str) -> Digest {
    Digest::of(of.as_bytes())
}

fn new_person(at: u8, account: &str, log: String) -> PersonRow {
    PersonRow {
        id: PersonId::mint(2, [at; 10]),
        account: account.to_owned(),
        administrator: false,
        admitted: true,
        rev: 3,
        log,
        read_at: 0,
        paused: crate::rows::Paused::No,
    }
}

fn new_athanor(at: u8, person: PersonId, state: AthanorState) -> AthanorRow {
    AthanorRow {
        id: AthanorId::mint(2, [at; 10]),
        person,
        name: "Athanor".to_owned(),
        state,
        rev: 5,
        archived_at: (state != AthanorState::Live).then_some(7),
    }
}

fn new_standing(
    at: u8,
    athanor: AthanorId,
    kind: StandingKind,
    state: StandingState,
) -> StandingRow {
    StandingRow {
        id: StandingId::mint(2, [at; 10]),
        athanor,
        kind,
        state,
        signing: None,
        rev: 2,
        made_at: 2,
    }
}

fn new_entry(at: u8, athanor: AthanorId, name: &str, state: EntryState) -> EntryRow {
    EntryRow {
        id: EntryId::mint(2, [at; 10]),
        athanor,
        name: name.to_owned(),
        kind: CredentialKind::ApiKey,
        provider: None,
        destination: Destination {
            hosts: vec![HostPattern::parse("api.example.com").expect("it is a host")],
            scheme: Scheme::Https,
            port: 443,
            methods: vec![Method::Post],
            paths: Vec::new(),
        },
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

/// A card of `athanor`'s that waits, each `at` another. Nothing has it yet.
#[cfg(test)]
pub(crate) fn a_card(at: u8, athanor: AthanorId) -> CardRow {
    new_card(at, athanor, CardState::Open)
}

fn new_card(at: u8, athanor: AthanorId, state: CardState) -> CardRow {
    let answered = matches!(state, CardState::Settled | CardState::Spent);
    CardRow {
        id: CardId::mint(2, [at; 10]),
        athanor,
        kind: CardKind::Line,
        asker: format!("run:{at}"),
        number: Some(1),
        digest: digest("what is asked"),
        manifest: Some(digest("a manifest")),
        line: Some("http:example.com".to_owned()),
        entry: None,
        shown: r#"{"title":"Send a request","facts":[]}"#.to_owned(),
        stored_call: None,
        frame: None,
        thread: None,
        audience_rev: None,
        revision: 0,
        state,
        verdict: answered.then_some(Verdict::AllowOnce),
        deadline: None,
        seq: 0,
    }
}

fn session(at: u8, person: PersonId, ended: bool) -> SessionRow {
    SessionRow {
        id: SessionId::mint(2, [at; 10]),
        token: digest(&format!("session {at}")),
        person,
        address: "https://home.example".to_owned(),
        signer: digest("an account's key"),
        ingress: Ingress::Loopback,
        device: None,
        opened_at: 2,
        expires_at: 1 << 50,
        ended,
    }
}

/// Everybody's seat, and every kind of thing of theirs in each state it can
/// be in. `sanctum` has one person, its administrator, and `other` is the
/// second it knows.
pub async fn fill(sanctum: &Sanctum, other: &Account) -> Filled {
    let log = other.log.iter().map(|entry| json::read(entry.as_bytes()));
    let log: Vec<_> = log.map(|entry| entry.expect("it is JSON")).collect();
    let state = State::walk(&log, &crate::people::Curves).expect("it is an account's log");
    let (account, log) = (other.identifier.clone(), json::write(&state.to_json()));
    let core = sanctum.core.clone();
    let filled = sanctum.core.store.write(Lane::Normal, move |tx| {
        let rows = core.rows_mut(tx);
        let known = rows.people_after("")?;
        let first = known.first().expect("its administrator signed in");
        let own = rows.athanor_of(first.id)?.expect("they have an athanor");
        let other = new_person(1, &account, log);
        let filled = seated(&rows, first.id, &other)?;
        things(&rows, core.store.home(), &own, filled)?;
        cards(&rows, own.id, AthanorId::mint(2, [1; 10]))?;
        Ok::<_, arca::StoreError>(filled)
    });
    filled.await.expect("the rows are written")
}

/// The people beside the first, the door, and who sits where.
fn seated(rows: &RowsMut<'_, '_>, first: PersonId, other: &PersonRow) -> Kept<Filled> {
    let idle = new_person(2, "per_idle", "{}".to_owned());
    let denied = PersonRow {
        admitted: false,
        ..new_person(3, "per_denied", "{}".to_owned())
    };
    for (at, person, state) in [
        (1, other, AthanorState::Live),
        (2, &idle, AthanorState::Live),
        (3, &denied, AthanorState::Archived),
    ] {
        rows.add_person(person)?;
        rows.add_athanor(&new_athanor(at, person.id, state))?;
    }
    for (id, door) in [
        ("per_idle", Door::Allow),
        ("per_denied", Door::Deny),
        (
            "inv_1",
            Door::Invitation {
                token: digest("an invitation"),
                label: "For a friend".to_owned(),
                expires_at: 1 << 50,
            },
        ),
    ] {
        rows.put_door(&DoorRow {
            id: id.to_owned(),
            door,
            by: first,
            at: 2,
        })?;
    }
    let group = SharedThreadRow {
        id: SharedThreadId::mint(2, [1; 10]),
        kind: ThreadKind::Group,
        title: "Us".to_owned(),
        pair_of: None,
        creator: first,
        state: ThreadState::Open,
        audience_rev: 4,
        rev: 6,
        closed_at: None,
        made_under: None,
    };
    let pair = SharedThreadRow {
        id: SharedThreadId::mint(2, [2; 10]),
        kind: ThreadKind::Pair,
        pair_of: Some(crate::tables::paired(first, denied.id)),
        state: ThreadState::Closed,
        closed_at: Some(8),
        ..group.clone()
    };
    rows.add_thread(&group)?;
    rows.add_thread(&pair)?;
    for (thread, person, archived) in [
        (group.id, first, false),
        (group.id, other.id, true),
        (pair.id, first, false),
    ] {
        rows.add_seat(&SeatRow {
            thread,
            person,
            aqua_listens: !archived,
            archived,
            seated_at: 9,
            since: 2,
        })?;
    }
    let standing = |at| StandingId::mint(2, [at; 10]);
    Ok(Filled {
        administrator: first,
        other: other.id,
        idle: idle.id,
        denied: denied.id,
        thread: group.id,
        schedule: standing(4),
        webhook: standing(5),
        feed: standing(6),
        denied_schedule: standing(9),
    })
}

/// What the first has, whose athanor is `own`, and what little the others do.
fn things(
    rows: &RowsMut<'_, '_>,
    home: prima::HomeId,
    own: &AthanorRow,
    filled: Filled,
) -> Kept<()> {
    let (mine, others) = (own.id, AthanorId::mint(2, [1; 10]));
    let me = own.person;

    let chat = EntryRow {
        kind: CredentialKind::Chat,
        ..new_entry(1, mine, "Telegram bot", EntryState::Live)
    };
    let authorizing = EntryRow {
        kind: CredentialKind::Oauth,
        grant: Some(PendingGrant {
            hash: digest("what they come back with"),
            attempt: Envelope("an attempt".to_owned()),
            asked: AskedGrant {
                client: chat.id,
                client_revision: 1,
                revision: 1,
                name: "Mail".to_owned(),
                provider: "Example".to_owned(),
                destination: chat.destination.clone(),
                oauth: OauthBinding {
                    token_endpoint: "https://api.example.com/token".to_owned(),
                    client_id: "client-1".to_owned(),
                },
                scopes: Vec::new(),
                redirect_uri: format!("{HOME}/back"),
            },
            expires_at: 1 << 50,
        }),
        ..new_entry(2, mine, "Mail", EntryState::Authorizing)
    };
    let key = new_entry(3, mine, "OpenAI", EntryState::Live);
    for entry in [
        &chat,
        &authorizing,
        &key,
        &new_entry(4, mine, "Old key", EntryState::Revoked),
        &new_entry(5, mine, "Put away", EntryState::Suspended),
        &new_entry(6, others, "Theirs", EntryState::Live),
    ] {
        rows.add_entry(entry)?;
    }
    rows.add_envelope(&vault::sealed(home, &key))?;
    rows.add_disclosure(&DisclosureRow {
        athanor: mine,
        recipient: "run:1".to_owned(),
        entry: key.id,
        revision: 1,
        field: "value".to_owned(),
        at: 2,
    })?;

    let suspended = |why: &str| StandingState::Suspended(why.to_owned());
    let denied = AthanorId::mint(2, [3; 10]);
    for (at, athanor, kind, state) in [
        (1, mine, StandingKind::Channel, StandingState::Active),
        (2, mine, StandingKind::Channel, suspended("paused")),
        (3, mine, StandingKind::Channel, StandingState::Revoked),
        (4, mine, StandingKind::Schedule, StandingState::Active),
        (5, mine, StandingKind::Webhook, StandingState::Active),
        (6, mine, StandingKind::Feed, StandingState::Active),
        (7, mine, StandingKind::Channel, StandingState::Active),
        (8, mine, StandingKind::Channel, suspended("unpaired")),
        (
            9,
            denied,
            StandingKind::Schedule,
            suspended("person_denied"),
        ),
    ] {
        let mut row = new_standing(at, athanor, kind, state);
        row.signing = (kind == StandingKind::Webhook).then_some(key.id);
        rows.add_standing(&row)?;
        match kind {
            // The first three call with a token of their own.
            StandingKind::Channel if at <= 3 => rows.add_channel(&ChannelRow {
                standing: row.id,
                athanor,
                allow_once: true,
                by: Carried::Token {
                    label: format!("Chat app {at}"),
                    hash: digest(&format!("token {at}")),
                },
            })?,
            StandingKind::Channel => {
                let paired = row.state == StandingState::Active;
                rows.add_channel(&ChannelRow {
                    standing: row.id,
                    athanor,
                    allow_once: paired,
                    by: Carried::Bridge(Bridged {
                        platform: Platform::Telegram,
                        bot: chat.id,
                        opener: None,
                        verify: None,
                        chat: paired.then(|| "chat-7".to_owned()),
                        user: paired.then(|| "user-7".to_owned()),
                        paired_by: paired.then(|| "message-7".to_owned()),
                        code: (!paired).then(|| PendingCode {
                            hash: digest("a code"),
                            expires_at: 1 << 50,
                            tries: 2,
                        }),
                    }),
                })?;
            }
            StandingKind::Schedule | StandingKind::Webhook | StandingKind::Feed => {}
        }
    }

    let entry = |text: &str| EntryRef::parse(text).expect("it is a reference");
    let shared = [
        (Subject::Entry(key.id), Audience::Person(filled.other), true),
        (
            Subject::Tincture(entry("t:local.weather-lookup:0.5.0")),
            Audience::Everyone,
            true,
        ),
        (
            Subject::Reagent(entry("r:local.http:2.0.4")),
            Audience::Thread(filled.thread),
            false,
        ),
    ];
    for (at, (subject, audience, live)) in (1..).zip(shared) {
        let share = ShareRow {
            id: ShareId::mint(2, [at; 10]),
            athanor: mine,
            subject,
            audience,
            cap_each: Some(3),
            cap_all: None,
            live,
            made_at: 2,
        };
        rows.add_share(&share)?;
        let used = ShareUse {
            share: share.id,
            person: filled.other,
            day: 1,
            uses: 2,
        };
        rows.put_share_use(mine, &used)?;
    }

    for (at, athanor, allow) in [(1, mine, true), (2, mine, false), (3, others, true)] {
        rows.put_answer(&AnswerRow {
            id: format!("ans_{at}"),
            athanor,
            caller: (at != 2).then(|| digest("a manifest")),
            line: format!("http:{at}.example.com"),
            kind: "http".to_owned(),
            allow,
            entry: None,
            share: None,
            thread: None,
            audience_rev: None,
            bound: None,
            named: "run".to_owned(),
            about: "Send a request".to_owned(),
            until: None,
            definition: (at == 3).then(|| "program:local".to_owned()),
        })?;
    }

    for (at, state) in [
        (1, DeviceState::Waiting),
        (2, DeviceState::Admitted),
        (3, DeviceState::Removed),
    ] {
        let admitted = state == DeviceState::Admitted;
        rows.add_device(&DeviceRow {
            kid: digest(&format!("device {at}")),
            person: me,
            name: format!("Phone {at}"),
            certificate: admitted.then(|| "a certificate".to_owned()),
            signer: admitted.then(|| digest("an account's key")),
            state,
            at: 2,
        })?;
    }
    // A token nobody has opened: what a restore must not leave open.
    rows.put_setup(&SetupRow {
        token: digest("a setup token"),
        spent_at: None,
        at: 1,
    })?;
    // One a device said hello through, one a browser alone came through,
    // one an earlier restore suspended, and one of a device that is let in
    // no more.
    let peers = [
        (1, Some(2), false),
        (2, None, false),
        (3, None, true),
        (4, Some(3), false),
    ];
    for (at, device, suspended) in peers {
        rows.put_link_peer(&LinkPeerRow {
            key: PeerKey::parse(&format!("{at:02x}").repeat(32)).expect("a tunnel key"),
            person: me,
            device: device.map(|at: u8| digest(&format!("device {at}"))),
            suspended,
            at: 2,
        })?;
    }
    for (at, person, ended) in [(1, me, false), (2, me, true), (3, filled.other, false)] {
        let session = session(at, person, ended);
        rows.add_session(&session)?;
        rows.add_frame(&FrameRow {
            id: FrameId::mint(2, [at; 10]),
            person,
            athanor: if person == me { mine } else { others },
            session: session.id,
            entry: entry("t:local.weather-lookup:0.5.0"),
            manifest: digest("a manifest"),
            binding: FrameBinding::Shared(filled.thread),
            share: None,
            expires_at: 1 << 50,
            open: !ended,
        })?;
    }
    // Each of the two visits an app the other shares.
    for (at, person, athanor, session) in [(4, me, others, 1), (5, filled.other, mine, 3)] {
        rows.add_frame(&FrameRow {
            id: FrameId::mint(2, [at; 10]),
            person,
            athanor,
            session: SessionId::mint(2, [session; 10]),
            entry: entry("t:local.weather-lookup:0.5.0"),
            manifest: digest("a manifest"),
            binding: FrameBinding::Tincture,
            share: Some(ShareId::mint(2, [2; 10])),
            expires_at: 1 << 50,
            open: true,
        })?;
    }
    rows.put_rate(&RateRow {
        caller: "somebody".to_owned(),
        bucket: "sign_in".to_owned(),
        began_at: 2,
        count: 3,
    })?;
    rows.put_settings(&SettingsRow {
        settings: "{}".to_owned(),
        revision: 1,
    })
}

/// A card in each state there is, one that a frame's call was approved on
/// and one that was allowed for good, and one of the other's that waits.
fn cards(rows: &RowsMut<'_, '_>, own: AthanorId, others: AthanorId) -> Kept<()> {
    let mut cards = [
        (1, own, CardState::Open),
        (2, own, CardState::Left),
        (3, own, CardState::Settled),
        (4, own, CardState::Spent),
        (5, own, CardState::Expired),
        (6, own, CardState::Withdrawn),
        (7, others, CardState::Open),
        (8, own, CardState::Settled),
        (9, own, CardState::Settled),
    ]
    .map(|(at, athanor, state)| new_card(at, athanor, state));
    let [.., approved, always] = &mut cards;
    approved.kind = CardKind::FrameRequest;
    approved.verdict = Some(Verdict::Approve);
    (approved.line, approved.number) = (None, None);
    approved.frame = Some(FrameId::mint(2, [1; 10]));
    let call = r#"{"app":"t:local.weather-lookup:0.5.0","operation":"run.start","args":{}}"#;
    approved.stored_call = Some(call.to_owned());
    always.verdict = Some(Verdict::AllowAlways);
    for mut card in cards {
        card.seq = rows.next_card_seq()?;
        rows.add_card(&card)?;
        rows.add_card_event(&CardEvent::of(&card))?;
    }
    Ok(())
}
