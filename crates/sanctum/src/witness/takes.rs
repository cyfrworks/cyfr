// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether a row that is kept in the place of another takes authority away:
//! whether somebody, or something that acts for them, could have done with the
//! row as it was what nobody can with the row as it is.
//!
//! Every change of a row is asked this where it is written (`RowsMut`), so a
//! path that takes something away cannot go uncounted for not being an
//! operation. A change that gives in one respect and takes in another takes.

use crate::ops::settings::Caps;
use crate::ops::system::Verdict;
use crate::rows::{
    AthanorRow, AthanorState, CardRow, CardState, Carried, ChannelRow, DeviceRow, DeviceState,
    Door, DoorRow, EntryRow, EntryState, LinkPeerRow, PersonRow, SessionRow, SettingsRow, SetupRow,
    ShareRow, SharedThreadRow, StandingRow, StandingState, ThreadState,
};

pub(crate) trait Takes {
    /// Whether this row takes authority away in the place of `was`.
    fn takes_from(&self, was: &Self) -> bool;
}

/// Whether `cap` lets anybody have less than the cap there `was`. None is no
/// cap.
fn is_less<N: PartialOrd>(cap: Option<N>, was: Option<N>) -> bool {
    cap.is_some_and(|cap| was.is_none_or(|was| cap < was))
}

impl Takes for PersonRow {
    fn takes_from(&self, was: &Self) -> bool {
        was.admitted && !self.admitted
            || was.administrator && !self.administrator
            || self.paused > was.paused
            || self.is_closed() && !was.is_closed()
    }
}

impl Takes for AthanorRow {
    fn takes_from(&self, was: &Self) -> bool {
        let shut = |state| match state {
            AthanorState::Live => 0,
            AthanorState::Archived => 1,
            AthanorState::Purging => 2,
        };
        shut(self.state) > shut(was.state)
    }
}

impl Takes for SharedThreadRow {
    fn takes_from(&self, was: &Self) -> bool {
        let shut = |state| match state {
            ThreadState::Open => 0,
            ThreadState::Closed => 1,
            ThreadState::Purging => 2,
        };
        shut(self.state) > shut(was.state)
    }
}

impl Takes for SessionRow {
    fn takes_from(&self, was: &Self) -> bool {
        self.ended && !was.ended || self.expires_at < was.expires_at
    }
}

impl Takes for DeviceRow {
    fn takes_from(&self, was: &Self) -> bool {
        let is_moved = self.state != was.state;
        is_moved && (self.state == DeviceState::Removed || was.state == DeviceState::Admitted)
    }
}

impl Takes for StandingRow {
    /// A secret that signs for it no more is somebody's who could have.
    fn takes_from(&self, was: &Self) -> bool {
        let is_moved = self.state != was.state;
        is_moved && (was.state == StandingState::Active || self.state == StandingState::Revoked)
            || was.signing.is_some() && self.signing != was.signing
    }
}

impl Takes for ChannelRow {
    /// A code that waits no more is somebody's who could have sent it.
    fn takes_from(&self, was: &Self) -> bool {
        let code = |row: &Self| match &row.by {
            Carried::Bridge(bridged) => bridged.code.as_ref().map(|code| code.hash),
            Carried::Token { .. } => None,
        };
        was.allow_once && !self.allow_once || code(was).is_some() && code(self) != code(was)
    }
}

impl Takes for EntryRow {
    fn takes_from(&self, was: &Self) -> bool {
        let is_moved = self.state != was.state;
        is_moved && (was.state == EntryState::Live || self.state == EntryState::Revoked)
            || was.disclosable && !self.disclosable
            || !was.destination.is_within(&self.destination)
            || was.placement != self.placement
    }
}

impl Takes for ShareRow {
    fn takes_from(&self, was: &Self) -> bool {
        was.live && !self.live
            || self.audience != was.audience
            || is_less(self.cap_each, was.cap_each)
            || is_less(self.cap_all, was.cap_all)
    }
}

impl Takes for CardRow {
    /// What it allowed once is somebody's who could have done it: it is used by
    /// being done, and is over where its time is cut short.
    fn takes_from(&self, was: &Self) -> bool {
        let allows = |row: &Self| {
            let once = matches!(row.verdict, Some(Verdict::AllowOnce | Verdict::Sign));
            once && row.state == CardState::Settled
        };
        allows(was) && (!allows(self) || self.deadline < was.deadline)
    }
}

impl Takes for SettingsRow {
    fn takes_from(&self, was: &Self) -> bool {
        let caps = |row: &Self| serde_json::from_str::<Caps>(&row.settings);
        let (Ok(now), Ok(was)) = (caps(self), caps(was)) else {
            return true;
        };
        is_less(now.athanor_bytes, was.athanor_bytes)
            || is_less(now.pairs_per_person, was.pairs_per_person)
            || is_less(now.seats_per_thread, was.seats_per_thread)
            || is_less(now.shared_threads_made, was.shared_threads_made)
    }
}

impl Takes for SetupRow {
    /// A token that was spent, or that another takes the place of, is
    /// somebody's who could have opened the home with it.
    fn takes_from(&self, was: &Self) -> bool {
        was.spent_at.is_none() && (self.spent_at.is_some() || self.token != was.token)
    }
}

impl Takes for LinkPeerRow {
    fn takes_from(&self, was: &Self) -> bool {
        self.person != was.person
    }
}

/// Whether the door's row `now` takes authority away in the place of `was`,
/// where either may be none. Whoever is kept out by a rule could have been let
/// in without one.
pub(crate) fn shuts(was: Option<&DoorRow>, now: Option<&DoorRow>) -> bool {
    let lets_in = |row: &DoorRow| match row.door {
        Door::Allow | Door::Invitation { .. } => true,
        Door::Deny => false,
    };
    match now {
        Some(now) => !lets_in(now) && was.is_none_or(lets_in),
        None => was.is_some_and(lets_in),
    }
}

#[cfg(test)]
mod tests {
    use prima::dest::Destination;
    use prima::digest::Digest;
    use prima::placement::Placement;
    use prima::teller::CredentialKind;
    use prima::{AthanorId, EntryId, Ingress, PersonId, SessionId, ShareId, StandingId};

    use super::*;
    use crate::authority::{self, StandingKind};
    use crate::rows::{Audience, CardKind, Paused};

    fn person(n: u8) -> PersonId {
        PersonId::mint(1, [n; 10])
    }

    fn entry(n: u8) -> EntryId {
        EntryId::mint(1, [n; 10])
    }

    const ATHANOR: fn() -> AthanorId = || AthanorId::mint(1, [1; 10]);

    /// A change of a row by its name, whether it takes, and whether the change
    /// back does.
    type Change<R> = (&'static str, fn(&mut R), bool, bool);

    /// Holds each of `changes` to what it says, and a row that stays as it is
    /// to taking nothing.
    fn held<R: Takes + Clone>(row: &R, changes: &[Change<R>]) {
        assert!(!row.takes_from(row));
        for (what, change, takes, back) in changes {
            let mut now = row.clone();
            change(&mut now);
            assert_eq!(now.takes_from(row), *takes, "{what}");
            assert_eq!(row.takes_from(&now), *back, "{what}, and back");
        }
    }

    #[test]
    fn a_persons_place_is_taken_by_what_lets_them_do_less() {
        let row = PersonRow {
            id: person(1),
            account: "alice".to_owned(),
            administrator: true,
            admitted: true,
            rev: 1,
            log: "{}".to_owned(),
            read_at: 5,
            paused: Paused::No,
            closed_after: None,
            unread: false,
        };
        held(
            &row,
            &[
                ("let in no more", |it| it.admitted = false, true, false),
                (
                    "an administrator no more",
                    |it| it.administrator = false,
                    true,
                    false,
                ),
                ("paused", |it| it.paused = Paused::Reached, true, false),
                ("closed", |it| it.close(prima::Seq(9)), true, false),
                (
                    "read again",
                    |it| (it.read_at, it.rev) = (9, 2),
                    false,
                    false,
                ),
            ],
        );
    }

    #[test]
    fn a_session_a_device_and_a_standing_are_taken_by_their_end() {
        let session = SessionRow {
            id: SessionId::mint(1, [1; 10]),
            token: Digest::of(b"token"),
            person: person(1),
            address: "https://home.example".to_owned(),
            signer: Digest::of(b"key"),
            ingress: Ingress::Proxy,
            device: None,
            opened_at: 1,
            expires_at: 10,
            at_latest: None,
            ended: false,
        };
        held(
            &session,
            &[
                ("ended", |it| it.ended = true, true, false),
                ("goes on for longer", |it| it.expires_at = 11, false, true),
            ],
        );
        let device = DeviceRow {
            kid: Digest::of(&[1; 32]),
            key: [1; 32],
            person: person(1),
            name: "a phone".to_owned(),
            calls_itself: None,
            certificate: None,
            signer: Digest::of(b"key"),
            state: DeviceState::Admitted,
            at: 1,
            here_at: 1,
        };
        held(
            &device,
            &[
                (
                    "suspended",
                    |it| it.state = DeviceState::Suspended,
                    true,
                    false,
                ),
                ("removed", |it| it.state = DeviceState::Removed, true, false),
                ("named", |it| it.name = "mine".to_owned(), false, false),
            ],
        );
        let standing = StandingRow {
            id: StandingId::mint(1, [1; 10]),
            athanor: ATHANOR(),
            kind: StandingKind::Webhook,
            state: StandingState::Active,
            signing: Some(entry(1)),
            rev: 1,
            made_at: 1,
        };
        held(
            &standing,
            &[
                (
                    "suspended",
                    |it| it.state = StandingState::Suspended("paused".to_owned()),
                    true,
                    false,
                ),
                (
                    "revoked",
                    |it| it.state = StandingState::Revoked,
                    true,
                    false,
                ),
                (
                    "signed for by another",
                    |it| it.signing = Some(entry(2)),
                    true,
                    true,
                ),
                ("signed for by none", |it| it.signing = None, true, false),
            ],
        );
        let suspended = StandingRow {
            state: StandingState::Suspended("paused".to_owned()),
            ..standing
        };
        let ends: fn(&mut StandingRow) = |it| it.state = StandingState::Revoked;
        held(&suspended, &[("revoked", ends, true, false)]);

        // As `contracts/authority.json` moves one: what gives back takes
        // nothing, and what is suspended already is by a restore no more so.
        let machine: serde_json::Value = serde_json::from_str(authority::WRITTEN).unwrap();
        let state = |word: &serde_json::Value| match word.as_str().unwrap() {
            "active" => StandingState::Active,
            "suspended" => StandingState::Suspended("paused".to_owned()),
            "revoked" => StandingState::Revoked,
            other => panic!("{other}"),
        };
        let moves = machine["machines"]["standing"]["moves"].as_array().unwrap();
        for step in moves {
            let was = StandingRow {
                state: state(&step["from"]),
                ..suspended.clone()
            };
            let now = StandingRow {
                state: state(&step["to"]),
                ..suspended.clone()
            };
            let takes = step["on"] != "reenable" && step["from"] != step["to"];
            assert_eq!(now.takes_from(&was), takes, "{step}");
        }
    }

    #[test]
    fn a_credential_and_a_share_are_taken_by_what_narrows_them() {
        let to = |text: &str| serde_json::from_str::<Destination>(text).unwrap();
        let wide = to(r#"{"hosts":["*.example.com"],"scheme":"https","port":443,
            "methods":["GET","POST"],"paths":[]}"#);
        let credential = EntryRow {
            id: entry(1),
            athanor: ATHANOR(),
            name: "a key".to_owned(),
            kind: CredentialKind::ApiKey,
            provider: None,
            destination: wide,
            placement: Some(Placement::declared("authorization: Bearer {}")),
            disclosable: true,
            preferred: false,
            state: EntryState::Live,
            revision: 1,
            entered: 1,
            oauth: None,
            sign_in_url: None,
            scopes: Vec::new(),
            expires_at: None,
            grant: None,
        };
        let narrower: fn(&mut EntryRow) = |it| {
            it.destination.methods.pop();
        };
        held(
            &credential,
            &[
                ("sent to less", narrower, true, false),
                ("sent elsewhere", |it| it.destination.port = 444, true, true),
                (
                    "sent as something else",
                    |it| it.placement = Some(Placement::declared("x-api-key: {}")),
                    true,
                    true,
                ),
                (
                    "disclosed no more",
                    |it| it.disclosable = false,
                    true,
                    false,
                ),
                (
                    "suspended",
                    |it| it.state = EntryState::Suspended,
                    true,
                    false,
                ),
                ("revoked", |it| it.state = EntryState::Revoked, true, false),
                (
                    "entered again",
                    |it| (it.revision, it.entered) = (2, 2),
                    false,
                    false,
                ),
                ("named", |it| it.name = "another".to_owned(), false, false),
            ],
        );
        let share = ShareRow {
            id: ShareId::mint(1, [1; 10]),
            athanor: ATHANOR(),
            entry: entry(1),
            audience: Audience::Everyone,
            cap_each: None,
            cap_all: Some(5),
            live: true,
            made_at: 1,
            revision: 1,
        };
        held(
            &share,
            &[
                ("ended", |it| it.live = false, true, false),
                (
                    "with another",
                    |it| it.audience = Audience::Person(person(2)),
                    true,
                    true,
                ),
                ("capped", |it| it.cap_each = Some(9), true, false),
                ("capped lower", |it| it.cap_all = Some(4), true, false),
            ],
        );
    }

    #[test]
    fn what_was_allowed_once_is_taken_by_its_use_and_by_the_end_of_its_time() {
        let card = |verdict| CardRow {
            id: prima::CardId::mint(1, [1; 10]),
            athanor: ATHANOR(),
            kind: CardKind::Line,
            asker: "turn".to_owned(),
            number: None,
            digest: Digest::of(b"card"),
            manifest: None,
            tool: None,
            line: None,
            entry: None,
            stood: None,
            shown: "{}".to_owned(),
            thread: None,
            audience_rev: None,
            revision: 1,
            state: CardState::Settled,
            verdict: Some(verdict),
            deadline: Some(9),
            seq: 1,
            asked_of: None,
            kept_from: None,
            put_away: Vec::new(),
            answered_on: None,
            answered_through: None,
            signed_by: None,
        };
        for verdict in [Verdict::AllowOnce, Verdict::Sign] {
            held(
                &card(verdict),
                &[
                    ("used", |it| it.state = CardState::Spent, true, false),
                    ("cut short", |it| it.deadline = Some(0), true, false),
                    ("shown again", |it| it.seq = 2, false, false),
                ],
            );
        }
        // Neither of these allows anything by itself.
        for verdict in [Verdict::Deny, Verdict::AllowAlways] {
            let ends: fn(&mut CardRow) = |it| it.deadline = Some(0);
            held(&card(verdict), &[("cut short", ends, false, false)]);
        }
        let waits = CardRow {
            state: CardState::Open,
            verdict: None,
            ..card(Verdict::Deny)
        };
        let ends: fn(&mut CardRow) = |it| it.state = CardState::Expired;
        held(&waits, &[("its time is up", ends, false, false)]);
    }

    #[test]
    fn a_cap_that_is_lower_or_new_takes_and_one_that_is_gone_gives() {
        let row = |settings: &str| SettingsRow {
            settings: settings.to_owned(),
            revision: 1,
        };
        for cap in [
            "athanor_bytes",
            "pairs_per_person",
            "seats_per_thread",
            "shared_threads_made",
        ] {
            let of = |most: u64| row(&format!(r#"{{"{cap}":{most}}}"#));
            let none = row("{}");
            for (was, now, takes) in [
                (&none, &of(5), true),
                (&of(5), &of(4), true),
                (&of(5), &of(5), false),
                (&of(5), &of(6), false),
                (&of(5), &none, false),
            ] {
                assert_eq!(now.takes_from(was), takes, "{was:?} to {now:?}");
            }
        }
    }

    #[test]
    fn whoever_the_door_lets_in_no_more_had_a_way_in() {
        let row = |door| DoorRow {
            id: "alice".to_owned(),
            door,
            by: person(1),
            at: 1,
        };
        let invited = || Door::Invitation {
            token: Digest::of(b"code"),
            label: "alice".to_owned(),
            expires_at: 9,
        };
        for (was, now, takes) in [
            (None, Some(Door::Allow), false),
            (None, Some(invited()), false),
            (None, Some(Door::Deny), true),
            (Some(Door::Allow), Some(Door::Deny), true),
            (Some(Door::Deny), Some(Door::Deny), false),
            (Some(Door::Deny), Some(Door::Allow), false),
            (Some(Door::Allow), None, true),
            (Some(invited()), None, true),
            (Some(Door::Deny), None, false),
        ] {
            let (was, now) = (was.map(row), now.map(row));
            assert_eq!(
                shuts(was.as_ref(), now.as_ref()),
                takes,
                "{was:?} to {now:?}"
            );
        }
        let setup = SetupRow {
            token: Digest::of(b"one"),
            spent_at: None,
            at: 1,
        };
        held(
            &setup,
            &[
                ("spent", |it| it.spent_at = Some(2), true, false),
                ("another", |it| it.token = Digest::of(b"two"), true, true),
            ],
        );
    }
}
