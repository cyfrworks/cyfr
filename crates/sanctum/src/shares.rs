// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shares: one owner's leave for others to use one thing of theirs, and the
//! only way anything in one person's athanor is used by another.

use std::sync::Arc;

use arca::{Access, AthanorGrant, Head, Tx, WriteTx};
use prima::teller::CredentialKind;
use prima::{AthanorId, Class, PersonId, Reason, Refusal, ShareId, SharedThreadId};

use crate::Core;
use crate::frames::FRAMES;
use crate::gate::{Found, NOWHERE};
use crate::live::{Live, whose};
use crate::rows::{Audience, EntryRow, ShareRow, ShareUse, Subject, ThreadState};
use crate::tables::{Rows, RowsMut};

/// Rises when a share is made, is shared with others than before, or ends.
pub(crate) const SHARES: Head = Head::new("sanctum.share.changed");

/// A share that ended, one of another audience, one whose owner stands no
/// more and one that never was, said alike.
pub(crate) const NOT_SHARED: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("share_not_found"),
    "There is no such share.",
);
const USED_UP: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("share_used_up"),
    "This was used as often as its owner allows in a day.",
);
const NOTHING: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("share_subject_not_found"),
    "You have nothing of that name to share.",
);
const ATTACHES_NOWHERE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("credential_not_shareable"),
    "Only a credential that runs send with their requests can be shared.",
);
const AN_ACCOUNT: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("credential_is_an_account"),
    "An account you signed in to cannot be shared.",
);
const DISCLOSABLE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("credential_disclosable"),
    "A credential that code may see cannot be shared.",
);
const UNBOUNDED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("credential_unbounded"),
    "Name the methods and the paths this may be sent to before you share it.",
);
const NOBODY_ELSE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("person_not_found"),
    "There is nobody else here of that id.",
);

const DAY_MS: u64 = 86_400_000;

/// The day `now` is in, counted from the epoch.
pub(crate) const fn day(now: u64) -> u64 {
    now / DAY_MS
}

/// A share that `person` may use in this transaction: the owner's athanor,
/// taken from the share's own row and from nothing a caller said.
#[must_use]
pub struct SharedUse<'x> {
    share: ShareId,
    owner: PersonId,
    user: PersonId,
    grant: AthanorGrant<'x>,
}

impl<'x> SharedUse<'x> {
    pub fn share(&self) -> ShareId {
        self.share
    }

    /// Whose it is, and on whose rights what it opens runs.
    pub fn owner(&self) -> PersonId {
        self.owner
    }

    /// Who uses it, for the record of the use.
    pub fn user(&self) -> PersonId {
        self.user
    }

    /// The owner's athanor, entered as a share of it.
    pub fn grant(&self) -> &AthanorGrant<'x> {
        &self.grant
    }
}

pub struct Shares {
    core: Arc<Core>,
}

impl Shares {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// The share, if `person` is of its audience in `tx` and its owner
    /// still stands: the row, who it is shared with now and the owner's
    /// standing are all read here. One that is revoked, one of another
    /// audience and one that never was are refused alike.
    pub fn enter<'x>(
        &self,
        tx: &impl Tx<'x>,
        person: PersonId,
        share: ShareId,
    ) -> Result<SharedUse<'x>, Refusal> {
        let core = &self.core;
        let owner = core.judge.shared(&core.rows(tx), person, share)?;
        let grant = AthanorGrant::mint(&core.cap, tx, owner.athanor, Access::Share, owner.standing);
        Ok(SharedUse {
            share,
            owner: owner.person,
            user: person,
            grant,
        })
    }

    /// Counts one use against the share's caps for the day, in the
    /// transaction that commits to the use. One past a cap is refused.
    pub fn count<'x>(&self, tx: &WriteTx<'x>, used: &SharedUse<'x>) -> Result<(), Refusal> {
        let core = &self.core;
        let day = day(tx.now().0);
        core.judge
            .count(&core.rows_mut(tx), used.share, used.user, day)
    }

    /// Ends every share of whatever `subject` names in the owner's athanor,
    /// with the frames open on them, in the commit that removes it. The
    /// reference of an entry names each of its versions, and one of a
    /// version that version alone. Whoever entered by a share ends none.
    pub fn revoke_of<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        subject: &str,
    ) -> Result<(), Refusal> {
        let subject = Subject::parse(subject).ok_or(NOTHING)?;
        if owner.access() != Access::Own {
            return Err(NOTHING);
        }
        let core = &self.core;
        core.judge
            .end_of(&core.rows_mut(tx), owner.athanor(), &subject)
    }
}

/// Ends every share `athanor` made, with the frames open on them and the
/// standing answers that name them, in the commit that has its person act
/// no more.
pub(crate) fn revoke_all(core: &Core, tx: &WriteTx<'_>, athanor: AthanorId) -> Result<(), Refusal> {
    core.judge.end_all(&core.rows_mut(tx), athanor)
}

/// What is decided of shares.
pub(crate) trait Sharing: Send + Sync {
    /// The owner of `share`, as found now, if `person` is of its audience
    /// as `rows` have it and its owner still stands (`Shares::enter`).
    fn shared(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        share: ShareId,
    ) -> Result<Found, Refusal>;

    /// Counts one use of `share` by `person` on `day`, if its caps leave
    /// room for one (`Shares::count`).
    fn count(
        &self,
        rows: &RowsMut<'_, '_>,
        share: ShareId,
        person: PersonId,
        day: u64,
    ) -> Result<(), Refusal>;

    /// Ends every share `athanor` made of what `subject` names
    /// (`Shares::revoke_of`).
    fn end_of(
        &self,
        rows: &RowsMut<'_, '_>,
        athanor: AthanorId,
        subject: &Subject,
    ) -> Result<(), Refusal>;

    /// Ends every share `athanor` made (`revoke_all`).
    fn end_all(&self, rows: &RowsMut<'_, '_>, athanor: AthanorId) -> Result<(), Refusal>;

    /// The credentials others share with `person` that they could use now,
    /// each with the share it is used by: those `shared` lets them into. A
    /// cap is counted when one is used, and hides none.
    fn offered(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
    ) -> Result<Vec<(ShareRow, EntryRow)>, Refusal>;
}

impl Sharing for Live {
    fn shared(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        share: ShareId,
    ) -> Result<Found, Refusal> {
        let share = rows.share(share)?.ok_or(NOT_SHARED)?;
        opened(rows, &share, person)?.ok_or(NOT_SHARED)
    }

    fn count(
        &self,
        rows: &RowsMut<'_, '_>,
        share: ShareId,
        person: PersonId,
        day: u64,
    ) -> Result<(), Refusal> {
        let row = rows.share(share)?.filter(|row| row.live);
        let row = row.ok_or(NOT_SHARED)?;
        let today = rows.share_uses(share, day)?;
        let all: u64 = today.iter().map(|used| used.uses).sum();
        let theirs = today.iter().find(|used| used.person == person);
        let theirs = theirs.map_or(0, |used| used.uses);
        let room = |cap: Option<u64>, used: u64| cap.is_none_or(|cap| used < cap);
        if !room(row.cap_each, theirs) || !room(row.cap_all, all) {
            return Err(USED_UP);
        }
        let used = ShareUse {
            share,
            person,
            day,
            uses: theirs + 1,
        };
        Ok(rows.put_share_use(row.athanor, &used)?)
    }

    fn end_of(
        &self,
        rows: &RowsMut<'_, '_>,
        athanor: AthanorId,
        subject: &Subject,
    ) -> Result<(), Refusal> {
        end_where(rows, athanor, |share| subject.holds(&share.subject))
    }

    fn end_all(&self, rows: &RowsMut<'_, '_>, athanor: AthanorId) -> Result<(), Refusal> {
        end_where(rows, athanor, |_| true)
    }

    fn offered(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
    ) -> Result<Vec<(ShareRow, EntryRow)>, Refusal> {
        offered(rows, person)
    }
}

/// `person` as found now, or none once the home lets them in no more.
fn standing(rows: &Rows<'_, '_>, person: PersonId) -> Result<Option<Found>, Refusal> {
    match whose(rows, person, None) {
        Ok(found) => Ok(Some(found)),
        Err(why) if why.class == Class::Unauthenticated => Ok(None),
        // Trouble of the home's own says nothing of them.
        Err(why) => Err(why),
    }
}

/// Whether `person` has a seat in `thread`, and it is open.
fn sits(rows: &Rows<'_, '_>, person: PersonId, thread: SharedThreadId) -> Result<bool, Refusal> {
    let open = rows
        .thread(thread)?
        .is_some_and(|row| row.state == ThreadState::Open);
    Ok(open && rows.seat(thread, person)?.is_some())
}

/// Whether `audience` has `person` in it now: someone the home lets in, and
/// that very person or one with a seat in that thread where it names one.
fn has(rows: &Rows<'_, '_>, audience: Audience, person: PersonId) -> Result<bool, Refusal> {
    let named = match audience {
        Audience::Person(one) => one == person,
        Audience::Thread(thread) => sits(rows, person, thread)?,
        Audience::Everyone => true,
    };
    Ok(named && standing(rows, person)?.is_some())
}

/// The owner of `share`, as found now, if `person` may use it: it is live,
/// they are of its audience and not its owner, a credential it is of may
/// still be lent, and its owner stands.
fn opened(
    rows: &Rows<'_, '_>,
    share: &ShareRow,
    person: PersonId,
) -> Result<Option<Found>, Refusal> {
    let Some(owner) = rows.athanor(share.athanor)?.map(|row| row.person) else {
        return Ok(None);
    };
    if !share.live || person == owner || !has(rows, share.audience, person)? {
        return Ok(None);
    }
    if let Subject::Entry(entry) = share.subject {
        let lent = |row: &EntryRow| row.live() && may_be_shared(row).is_ok();
        if !rows.entry(entry)?.as_ref().is_some_and(lent) {
            return Ok(None);
        }
    }
    standing(rows, owner)
}

/// Every share `person` may use now, each with its owner, in the order of
/// their ids.
pub(crate) fn offered_to(
    rows: &Rows<'_, '_>,
    person: PersonId,
) -> Result<Vec<(ShareRow, Found)>, Refusal> {
    let mut offered = Vec::new();
    for share in rows.shares_to(person)? {
        if let Some(owner) = opened(rows, &share, person)? {
            offered.push((share, owner));
        }
    }
    Ok(offered)
}

/// The credentials others share with `person` that they could use now, each
/// with the share it is used by.
pub(crate) fn offered(
    rows: &Rows<'_, '_>,
    person: PersonId,
) -> Result<Vec<(ShareRow, EntryRow)>, Refusal> {
    let mut offered = Vec::new();
    for (share, _) in offered_to(rows, person)? {
        if let Subject::Entry(entry) = share.subject
            && let Some(entry) = rows.entry(entry)?
        {
            offered.push((share, entry));
        }
    }
    Ok(offered)
}

/// Whether a credential may be lent to others: one that a run sends with
/// its requests, that no code is ever shown, that is nobody's account, and
/// that is bound to methods and paths.
fn may_be_shared(entry: &EntryRow) -> Result<(), Refusal> {
    match entry.kind {
        CredentialKind::ApiKey | CredentialKind::Bundle => {}
        CredentialKind::Oauth => return Err(AN_ACCOUNT),
        CredentialKind::OauthClient
        | CredentialKind::Registry
        | CredentialKind::Chat
        | CredentialKind::Signing => return Err(ATTACHES_NOWHERE),
    }
    let to = &entry.destination;
    if entry.disclosable {
        Err(DISCLOSABLE)
    } else if to.methods.is_empty() || to.paths.is_empty() {
        Err(UNBOUNDED)
    } else {
        Ok(())
    }
}

/// What `named` is of the grant's own athanor, if it may be shared.
pub(crate) fn subject<'x>(
    core: &Core,
    tx: &WriteTx<'x>,
    owner: &AthanorGrant<'x>,
    named: &str,
) -> Result<Subject, Refusal> {
    let subject = Subject::parse(named).ok_or(NOTHING)?;
    match &subject {
        Subject::Entry(entry) => {
            let entry = core
                .rows(tx)
                .entry(*entry)?
                .filter(|row| row.live() && row.athanor == owner.athanor());
            may_be_shared(&entry.ok_or(NOTHING)?)?;
        }
        Subject::Tincture(entry) | Subject::Reagent(entry) => {
            let held = core.entries.manifest(&tx.read_athanor(owner), entry)?;
            held.ok_or(NOTHING)?;
        }
    }
    Ok(subject)
}

/// Whether `owner` may share with `audience`: someone else the home lets
/// in, those of a thread the owner sits in, or everyone. A thread they have
/// no seat in is refused as one that is not there.
pub(crate) fn may_share_with(
    rows: &Rows<'_, '_>,
    owner: PersonId,
    audience: Audience,
) -> Result<(), Refusal> {
    match audience {
        Audience::Person(person) if person == owner || !has(rows, audience, person)? => {
            Err(NOBODY_ELSE)
        }
        Audience::Thread(thread) if !sits(rows, owner, thread)? => Err(NOWHERE),
        Audience::Person(_) | Audience::Thread(_) | Audience::Everyone => Ok(()),
    }
}

/// Shares `share` with `audience` from here on. The frames of whoever is
/// not of it end.
pub(crate) fn share_with(
    rows: &RowsMut<'_, '_>,
    mut share: ShareRow,
    audience: Audience,
) -> Result<(), Refusal> {
    share.audience = audience;
    rows.set_share(&share)?;
    close(rows, share.id, |person| Ok(!has(rows, audience, person)?))?;
    rows.signal(SHARES);
    Ok(())
}

/// Ends the frames open on `share` of those whom it `ends` for.
fn close(
    rows: &RowsMut<'_, '_>,
    share: ShareId,
    ends: impl Fn(PersonId) -> Result<bool, Refusal>,
) -> Result<(), Refusal> {
    for mut frame in rows.frames_by(share)? {
        if ends(frame.person)? {
            frame.open = false;
            rows.set_frame(&frame)?;
            rows.signal(FRAMES);
        }
    }
    Ok(())
}

/// Ends `share` for good, with the frames open on it and every standing
/// answer that names it.
pub(crate) fn end(rows: &RowsMut<'_, '_>, mut share: ShareRow) -> Result<(), Refusal> {
    share.live = false;
    rows.set_share(&share)?;
    close(rows, share.id, |_| Ok(true))?;
    rows.drop_answers_by_share(share.id)?;
    rows.signal(SHARES);
    Ok(())
}

fn end_where(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    ends: impl Fn(&ShareRow) -> bool,
) -> Result<(), Refusal> {
    let made = rows.shares_of(athanor)?.into_iter();
    made.filter(|share| share.live && ends(share))
        .try_for_each(|share| end(rows, share))
}

/// Ends what is shared of a credential that was stored again as `now`, if
/// others could do more with it than they were given: it goes anywhere it
/// did not go as it `was`, or it may be lent no more.
pub(crate) fn replaced(
    rows: &RowsMut<'_, '_>,
    was: &EntryRow,
    now: &EntryRow,
) -> Result<(), Refusal> {
    if may_be_shared(now).is_ok() && now.destination.is_within(&was.destination) {
        return Ok(());
    }
    end_where(rows, now.athanor, |share| {
        share.subject == Subject::Entry(now.id)
    })
}

#[cfg(test)]
mod tests {
    use arca::Lane;
    use prima::digest::Digest;
    use prima::{EntryId, EntryRef, FrameId, Ingress, SessionId};

    use super::*;
    use crate::frames::FrameBinding;
    use crate::rows::{AnswerRow, FrameRow, SessionRow};
    use crate::testing::{self, LiveGate, Parts, athanor_of};
    use crate::{Sanctum, VaultEntry};

    const TINCTURE: &str = "t:local.weather-lookup:0.5.0";

    fn person(number: u8) -> PersonId {
        PersonId::mint(1, [number; 10])
    }

    fn share(number: u8) -> ShareId {
        ShareId::mint(1, [number; 10])
    }

    fn entry() -> EntryId {
        EntryId::mint(1, [1; 10])
    }

    /// A share of the first person's, of `subject` with `audience`.
    fn made(number: u8, subject: Subject, audience: Audience) -> ShareRow {
        ShareRow {
            id: share(number),
            athanor: athanor_of(person(1)),
            subject,
            audience,
            cap_each: None,
            cap_all: None,
            live: true,
            made_at: 1,
        }
    }

    /// A frame of `person`'s, open on `share`, and the answer they gave that
    /// names both the share and what it is of.
    fn visit(
        rows: &RowsMut<'_, '_>,
        number: u8,
        person: PersonId,
        share: ShareId,
    ) -> Result<(), Refusal> {
        let digest = Digest::of(&[number]);
        let session = SessionId::mint(1, [number; 10]);
        rows.add_session(&SessionRow {
            id: session,
            token: digest,
            person,
            address: testing::HOME.to_owned(),
            signer: digest,
            ingress: Ingress::Loopback,
            device: None,
            opened_at: 1,
            expires_at: 2,
            ended: false,
        })?;
        rows.add_frame(&FrameRow {
            id: FrameId::mint(1, [number; 10]),
            person,
            athanor: athanor_of(person),
            session,
            entry: EntryRef::parse(TINCTURE).unwrap(),
            manifest: digest,
            binding: FrameBinding::Tincture,
            share: Some(share),
            expires_at: 2,
            open: true,
        })?;
        rows.put_answer(&AnswerRow {
            id: format!("ans_{number}"),
            athanor: athanor_of(person),
            caller: Some(digest),
            line: format!("credential:{share}"),
            kind: "credential".to_owned(),
            allow: true,
            entry: Some(entry()),
            share: Some(share),
            thread: None,
            audience_rev: None,
            bound: None,
            named: "a run".to_owned(),
            about: "a request".to_owned(),
            until: None,
        })?;
        Ok(())
    }

    /// Three people. The first shares a credential and the tincture with
    /// everyone, by shares 1 and 2, and the second and the third each have a
    /// frame open on, and an answer that names, both.
    async fn home() -> Sanctum {
        let sanctum = LiveGate.sanctum(Parts::default());
        for number in 1..=3 {
            testing::resident(&sanctum, person(number)).await;
        }
        let kept = VaultEntry {
            entry: entry(),
            revision: 1,
            name: "OpenAI".to_owned(),
            destination: serde_json::from_str(
                r#"{"hosts":["api.example.com"],"scheme":"https","port":443,
                "methods":["POST"],"paths":["/v1"]}"#,
            )
            .unwrap(),
            disclosable: false,
            live: true,
        };
        testing::store(&sanctum, person(1), CredentialKind::ApiKey, kept).await;
        let core = sanctum.core.clone();
        let written = sanctum.core.store.write(Lane::Normal, move |tx| {
            let rows = core.rows_mut(tx);
            let everyone = Audience::Everyone;
            rows.add_share(&made(1, Subject::Entry(entry()), everyone))?;
            let tincture = Subject::parse(TINCTURE).unwrap();
            rows.add_share(&made(2, tincture, everyone))?;
            for (number, person_, share_) in [(1, 2, 1), (2, 3, 1), (3, 2, 2), (4, 3, 2)] {
                visit(&rows, number, person(person_), share(share_))?;
            }
            Ok::<_, Refusal>(())
        });
        written.await.unwrap();
        sanctum
    }

    /// Does `change` in a commit, and says which shares are live, and which
    /// frames are open and which answers stand of the four.
    async fn after(
        sanctum: &Sanctum,
        change: impl FnOnce(&Core, &WriteTx<'_>) -> Result<(), Refusal> + Send + 'static,
    ) -> ([bool; 2], [bool; 4], [bool; 4]) {
        let core = sanctum.core.clone();
        let changed = sanctum.core.store.write(Lane::Control, move |tx| {
            change(&core, tx)?;
            let rows = core.rows(tx);
            let live = [1, 2].map(|n| rows.share(share(n)).unwrap().unwrap().live);
            let open = [1, 2, 3, 4].map(|n| {
                let row = rows.frame(FrameId::mint(1, [n; 10])).unwrap();
                row.unwrap().open
            });
            let stand = [1, 2, 3, 4].map(|n| {
                let answer = rows.answer_named(&format!("ans_{n}"));
                answer.unwrap().is_some()
            });
            Ok::<_, Refusal>((live, open, stand))
        });
        changed.await.unwrap()
    }

    fn offered(core: &Core, tx: &WriteTx<'_>, person: PersonId) -> Vec<(ShareRow, EntryRow)> {
        core.judge.offered(&core.rows(tx), person).unwrap()
    }

    #[tokio::test]
    async fn a_share_ends_with_its_frames_and_the_answers_that_name_it() {
        let sanctum = home().await;
        let nothing = after(&sanctum, |_, _| Ok(())).await;
        assert_eq!(nothing, ([true; 2], [true; 4], [true; 4]));
        let ended = after(&sanctum, |core, tx| {
            let subject = Subject::parse(TINCTURE).unwrap();
            let rows = core.rows_mut(tx);
            core.judge.end_of(&rows, athanor_of(person(1)), &subject)
        });
        let left = [true, true, false, false];
        assert_eq!(ended.await, ([true, false], left, left));
    }

    #[tokio::test]
    async fn every_share_of_an_athanor_ends_at_once() {
        let sanctum = home().await;
        // Another's have nothing to do with it.
        let other = after(&sanctum, |core, tx| {
            revoke_all(core, tx, athanor_of(person(2)))
        });
        assert_eq!(other.await, ([true; 2], [true; 4], [true; 4]));
        let all = after(&sanctum, |core, tx| {
            revoke_all(core, tx, athanor_of(person(1)))
        });
        assert_eq!(all.await, ([false; 2], [false; 4], [false; 4]));
    }

    /// An answer that names the credential goes with it, by whichever share
    /// it was given.
    #[tokio::test]
    async fn a_credential_ends_with_every_answer_that_names_it() {
        let sanctum = home().await;
        let ended = after(&sanctum, |core, tx| {
            let rows = core.rows_mut(tx);
            core.judge.revoke(&rows, athanor_of(person(1)), entry())
        });
        let frames = [false, false, true, true];
        assert_eq!(ended.await, ([false, true], frames, [false; 4]));
    }

    /// Whoever is still shared with goes on where they were.
    #[tokio::test]
    async fn a_share_with_others_ends_the_frames_of_those_it_is_not_with() {
        let sanctum = home().await;
        let changed = after(&sanctum, |core, tx| {
            let rows = core.rows_mut(tx);
            let row = rows.share(share(2))?.unwrap();
            share_with(&rows, row, Audience::Person(person(3)))
        });
        let frames = [true, true, false, true];
        assert_eq!(changed.await, ([true; 2], frames, [true; 4]));
    }

    /// The credentials someone may use are those `enter` lets them into, each
    /// with its share, and never the owner's own or anything but a
    /// credential.
    #[tokio::test]
    async fn a_credential_is_offered_to_whoever_may_use_it() {
        let sanctum = home().await;
        let core = sanctum.core.clone();
        let read = sanctum.core.store.write(Lane::Normal, move |tx| {
            let rows = core.rows_mut(tx);
            let kept = rows.entry(entry())?.unwrap();
            let row = rows.share(share(1))?.unwrap();
            let one = vec![(row.clone(), kept.clone())];
            let who = |tx: &WriteTx<'_>| [1, 2, 3].map(|n| offered(&core, tx, person(n)));
            assert_eq!(who(tx), [Vec::new(), one.clone(), one.clone()]);
            share_with(&rows, row, Audience::Person(person(3)))?;
            assert_eq!(who(tx).map(|it| it.len()), [0, 0, 1]);
            let mut waits = kept;
            waits.state = crate::rows::EntryState::Suspended;
            rows.set_entry(&waits)?;
            assert_eq!(who(tx).map(|it| it.len()), [0, 0, 0]);
            Ok::<_, Refusal>(())
        });
        read.await.unwrap();
    }

    /// A thread that closed has nobody in it, whatever seats it still has.
    #[tokio::test]
    async fn a_thread_that_closed_is_nobodys_audience() {
        let sanctum = home().await;
        let thread = SharedThreadId::mint(1, [1; 10]);
        for number in [1, 2] {
            testing::seat(&sanctum, thread, person(number)).await;
        }
        let core = sanctum.core.clone();
        let read = sanctum.core.store.write(Lane::Normal, move |tx| {
            let rows = core.rows_mut(tx);
            let audience = Audience::Thread(thread);
            let row = rows.share(share(1))?.unwrap();
            share_with(&rows, row, audience)?;
            let enters = || core.judge.shared(&rows, person(2), share(1)).is_ok();
            let shares = || may_share_with(&rows, person(1), audience).is_ok();
            assert_eq!((enters(), shares()), (true, true));
            let mut closed = rows.thread(thread)?.unwrap();
            closed.state = ThreadState::Closed;
            rows.set_thread(&closed)?;
            assert_eq!((enters(), shares()), (false, false));
            Ok::<_, Refusal>(())
        });
        read.await.unwrap();
    }

    /// Whoever watches is told that a share ended, and whoever serves a frame
    /// that one closed.
    #[tokio::test]
    async fn that_a_share_ended_is_told() {
        let sanctum = home().await;
        let store = &sanctum.core.store;
        let (shares, frames) = (store.signal(SHARES), store.signal(FRAMES));
        let before = (*shares.borrow(), *frames.borrow());
        let _ = after(&sanctum, |core, tx| {
            revoke_all(core, tx, athanor_of(person(1)))
        })
        .await;
        let told = (*shares.borrow() > before.0, *frames.borrow() > before.1);
        assert_eq!(told, (true, true));
    }
}
