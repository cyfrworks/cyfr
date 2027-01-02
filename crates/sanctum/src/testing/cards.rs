// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of cards.

use std::marker::PhantomData;

use prima::identity::State;
use prima::json;
use prima::teller::SessionOwner;

use super::*;
use crate::authority::StandingKind;
use crate::cards::{Asking, Defined, Definition, EntryField, Program, ProgramKey, ToolServer};
use crate::custody::Reader;
use crate::people::Curves;
use crate::rows::{AthanorRow, Carried, ChannelRow, PersonRow, StandingRow};
use crate::tables::RowsMut;

impl Asking for Allow {
    fn confirmed<'x>(
        &self,
        _core: &Core,
        _tx: &WriteTx<'x>,
        admission: &Admission,
    ) -> Result<Confirmed<'x>, Refusal> {
        let asked = admission.digest.ok_or(NOT_SIGNED)?;
        let (person, digest) = match &self.signatures {
            // Where nobody signs, every change is one its caller confirmed.
            None => (admission.basis.found.person, asked),
            Some(signatures) => signatures.spend(admission.confirmation).ok_or(NOT_SIGNED)?,
        };
        Ok(Confirmed {
            person,
            digest,
            call: (admission.named.clone(), asked),
            resource: None,
            details: BTreeMap::new(),
            stood: None,
            used_in: PhantomData,
        })
    }

    fn line(
        &self,
        core: &Core,
        _tx: &WriteTx<'_>,
        line: Line,
        _is_watched: bool,
    ) -> Result<Checked, Refusal> {
        let answer = match &self.lines {
            None => LineAnswer::Allow,
            Some(script) => lock(script)
                .pop_front()
                .unwrap_or(LineAnswer::Refuse(ABSENT)),
        };
        Ok(match answer {
            LineAnswer::Allow => Checked::Allowed(allow(core, line)),
            LineAnswer::Ask(card) => Checked::Asked(card),
            LineAnswer::Refuse(why) => Checked::Refused(why),
        })
    }

    /// What a test's script allowed stands.
    fn stands_still(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        allowed: Allowed,
    ) -> Result<Allowed, Refusal> {
        Ok(allowed)
    }

    fn leave(&self, _core: &Core, _tx: &WriteTx<'_>, _card: CardId) -> Result<(), Refusal> {
        Ok(())
    }

    fn registry(
        &self,
        core: &Core,
        _rows: &Rows<'_, '_>,
        athanor: AthanorId,
        (entry, _): (EntryId, Option<u64>),
        placement: &Placement,
    ) -> Result<Allowed, Refusal> {
        let kind = CredentialKind::Registry;
        let credential = attachable(core, athanor, entry, kind, None, Some(placement.clone()));
        Ok(Allowed {
            line: Digest::of(entry.to_string().as_bytes()),
            credential: Some(Box::new(credential)),
            lent: None,
            disclosure: None,
        })
    }

    fn is_for_registry(
        &self,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _entry: EntryId,
        _reads: (&str, &Placement),
    ) -> Result<(), Refusal> {
        Ok(())
    }

    fn registry_reads(
        &self,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _entry: EntryId,
        _url: &str,
    ) -> Result<bool, Refusal> {
        Ok(true)
    }

    fn define<'x>(
        &self,
        _core: &Core,
        _tx: &WriteTx<'x>,
        _athanor: AthanorId,
        _admission: &Admission,
        _signed: Confirmed<'x>,
        _definition: &Definition,
    ) -> Result<(), Refusal> {
        Ok(())
    }

    /// Whatever is given fits.
    fn fits(
        &self,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _definition: &Definition,
    ) -> Result<Vec<String>, Refusal> {
        Ok(Vec::new())
    }

    /// Nobody takes anything back here.
    fn lost(
        &self,
        _core: &Core,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _definition: &Definition,
    ) -> Result<Vec<EntryId>, Refusal> {
        Ok(Vec::new())
    }

    /// One bound to where the server is.
    fn tool_server(
        &self,
        core: &Core,
        _rows: &Rows<'_, '_>,
        athanor: AthanorId,
        server: &ToolServer,
        method: Method,
        line: Digest,
    ) -> Result<Allowed, Refusal> {
        let at = crate::grants::target(&server.url, method).map(|at| Destination {
            hosts: HostPattern::parse(at.host).into_iter().collect(),
            scheme: at.scheme,
            port: at.port,
            methods: vec![method],
            paths: Vec::new(),
        });
        let (kind, placement) = (CredentialKind::ApiKey, Some(server.placement.clone()));
        let credential = attachable(core, athanor, server.entry, kind, at, placement);
        Ok(Allowed {
            line,
            credential: Some(Box::new(credential)),
            lent: None,
            disclosure: None,
        })
    }

    fn program_may(
        &self,
        core: &Core,
        _rows: &Rows<'_, '_>,
        athanor: AthanorId,
        program: &Program,
    ) -> Result<Vec<VaultEntry>, Refusal> {
        let held = program.environment.iter().map(|EntryField { entry, .. }| {
            let kind = CredentialKind::ApiKey;
            let binding = attachable(core, athanor, *entry, kind, None, None).binding;
            VaultEntry {
                entry: *entry,
                revision: binding.revision,
                name: entry.to_string(),
                destination: binding.destination,
                placement: binding.placement,
                disclosable: true,
                live: true,
                entered: binding.revision,
                expires_at: None,
            }
        });
        Ok(held.collect())
    }

    fn program_session(
        &self,
        core: &Core,
        _tx: &WriteTx<'_>,
        athanor: AthanorId,
        program: &Program,
        to: &SessionOwner,
    ) -> Result<Vec<Allowed>, Refusal> {
        let shown = program.environment.iter().map(|shown| {
            let (entry, field) = (shown.entry, shown.field().to_owned());
            let kind = CredentialKind::ApiKey;
            let mut held = attachable(core, athanor, entry, kind, None, None);
            held.binding.disclosable = true;
            let to = Reader::Session(to.clone());
            Allowed {
                line: Digest::of(entry.to_string().as_bytes()),
                credential: None,
                lent: None,
                disclosure: Some(Box::new(Disclosure::unrecorded(held, field, to))),
            }
        });
        Ok(shown.collect())
    }

    /// One bound to where the request goes.
    fn program_key(
        &self,
        core: &Core,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        (program, key): (&Program, &ProgramKey),
        (method, url): (Method, &str),
        line: Digest,
    ) -> Result<Allowed, Refusal> {
        let server = ToolServer {
            name: program.name.clone(),
            definition: program.definition,
            url: url.to_owned(),
            entry: key.entry,
            placement: key.placement.clone(),
        };
        self.tool_server(core, rows, athanor, &server, method, line)
    }

    fn undefine(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _athanor: AthanorId,
        _defined: Defined<'_>,
    ) -> Result<(), Refusal> {
        Ok(())
    }
}

impl Asking for Refuse {
    fn confirmed<'x>(
        &self,
        _core: &Core,
        _tx: &WriteTx<'x>,
        _admission: &Admission,
    ) -> Result<Confirmed<'x>, Refusal> {
        Err(self.why.clone())
    }

    fn line(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _line: Line,
        _is_watched: bool,
    ) -> Result<Checked, Refusal> {
        Ok(Checked::Refused(self.why.clone()))
    }

    fn stands_still(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _allowed: Allowed,
    ) -> Result<Allowed, Refusal> {
        Err(self.why.clone())
    }

    fn leave(&self, _core: &Core, _tx: &WriteTx<'_>, _card: CardId) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn registry(
        &self,
        _core: &Core,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _entry: (EntryId, Option<u64>),
        _placement: &Placement,
    ) -> Result<Allowed, Refusal> {
        Err(self.why.clone())
    }

    fn is_for_registry(
        &self,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _entry: EntryId,
        _reads: (&str, &Placement),
    ) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn registry_reads(
        &self,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _entry: EntryId,
        _url: &str,
    ) -> Result<bool, Refusal> {
        Err(self.why.clone())
    }

    fn define<'x>(
        &self,
        _core: &Core,
        _tx: &WriteTx<'x>,
        _athanor: AthanorId,
        _admission: &Admission,
        _signed: Confirmed<'x>,
        _definition: &Definition,
    ) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn fits(
        &self,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _definition: &Definition,
    ) -> Result<Vec<String>, Refusal> {
        Err(self.why.clone())
    }

    /// Nothing was given.
    fn lost(
        &self,
        _core: &Core,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _definition: &Definition,
    ) -> Result<Vec<EntryId>, Refusal> {
        Ok(Vec::new())
    }

    fn tool_server(
        &self,
        _core: &Core,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _server: &ToolServer,
        _method: Method,
        _line: Digest,
    ) -> Result<Allowed, Refusal> {
        Err(self.why.clone())
    }

    fn program_may(
        &self,
        _core: &Core,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _program: &Program,
    ) -> Result<Vec<VaultEntry>, Refusal> {
        Err(self.why.clone())
    }

    fn program_session(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _athanor: AthanorId,
        _program: &Program,
        _to: &SessionOwner,
    ) -> Result<Vec<Allowed>, Refusal> {
        Err(self.why.clone())
    }

    fn program_key(
        &self,
        _core: &Core,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _of: (&Program, &ProgramKey),
        _to: (Method, &str),
        _line: Digest,
    ) -> Result<Allowed, Refusal> {
        Err(self.why.clone())
    }

    fn undefine(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _athanor: AthanorId,
        _defined: Defined<'_>,
    ) -> Result<(), Refusal> {
        Err(self.why.clone())
    }
}

/// Runs `change` on the rows of `sanctum`'s home, as whoever keeps them does.
async fn kept<T: Send + 'static>(
    sanctum: &Sanctum,
    change: impl FnOnce(&RowsMut<'_, '_>, u64) -> crate::rows::Kept<T> + Send + 'static,
) -> T {
    let core = sanctum.core.clone();
    let kept = sanctum.core.store.write(Lane::Normal, move |tx| {
        change(&core.rows_mut(tx), tx.now().0)
    });
    kept.await.expect("a test's rows are written")
}

/// Has a live home let `account` in as it let in the first: a person who
/// administers nothing, with an athanor of their own.
pub async fn lets_in(sanctum: &Sanctum, account: &Account) -> PersonId {
    let log = account.log.iter().map(|it| json::read(it.as_bytes()));
    let log = log.collect::<Result<Vec<_>, _>>().expect("a log reads");
    let state = State::walk(&log, &Curves).expect("an account's log is good");
    let log = json::write(&state.to_json());
    let (account, drawn) = (account.identifier.clone(), numbered(1));
    let person = kept(sanctum, move |rows, now| {
        let person = PersonRow {
            id: PersonId::mint(now, drawn),
            account,
            administrator: false,
            admitted: true,
            rev: 1,
            log,
            read_at: 0,
            paused: crate::rows::Paused::No,
            closed_after: None,
            unread: false,
        };
        rows.add_person(&person)?;
        rows.add_athanor(&AthanorRow {
            id: AthanorId::mint(now, drawn),
            person: person.id,
            name: ATHANOR.to_owned(),
            state: AthanorState::Live,
            rev: 1,
            archived_at: None,
        })?;
        Ok(person.id)
    });
    person.await
}

/// Has a stored credential be `kind`, at `provider`, and its person's
/// default or not.
pub async fn makes(
    sanctum: &Sanctum,
    entry: EntryId,
    kind: CredentialKind,
    provider: Option<&str>,
    preferred: bool,
) {
    let provider = provider.map(str::to_owned);
    let made = kept(sanctum, move |rows, _| {
        let mut row = rows.entry(entry)?.expect("the credential is stored");
        (row.kind, row.provider, row.preferred) = (kind, provider, preferred);
        rows.set_entry(&row)
    });
    made.await;
}

/// Has a stored credential go in `placement` of a request, or in none as one
/// does that was stored before it said where.
pub async fn places(sanctum: &Sanctum, entry: EntryId, placement: Option<Placement>) {
    let placed = kept(sanctum, move |rows, _| {
        let mut row = rows.entry(entry)?.expect("the credential is stored");
        row.placement = placement;
        rows.set_entry(&row)
    });
    placed.await;
}

/// Has a stored credential go to its next revision with nobody asked, as an
/// account's does when its tokens are renewed.
pub async fn renews(sanctum: &Sanctum, entry: EntryId) {
    goes_on(sanctum, entry, false).await;
}

/// Has the person of a stored credential enter it anew, or authorize the
/// account it is again.
pub async fn enters_anew(sanctum: &Sanctum, entry: EntryId) {
    goes_on(sanctum, entry, true).await;
}

/// Has a stored credential go to its next revision, by its person where they
/// enter it.
async fn goes_on(sanctum: &Sanctum, entry: EntryId, is_entered: bool) {
    let renewed = kept(sanctum, move |rows, _| {
        let mut row = rows.entry(entry)?.expect("the credential is stored");
        let sealed = rows.envelope(entry, row.revision)?;
        row.revision += 1;
        if is_entered {
            row.entered = row.revision;
        }
        rows.set_entry(&row)?;
        let mut sealed = sealed.expect("its secret is sealed");
        sealed.binding.revision = row.revision;
        crate::vault::keep(rows, &sealed)
    });
    renewed.await;
}

/// Has a stored credential be in use no more until its person gives it back.
pub async fn suspends(sanctum: &Sanctum, entry: EntryId) {
    let suspended = kept(sanctum, move |rows, _| {
        let mut row = rows.entry(entry)?.expect("the credential is stored");
        row.state = crate::rows::EntryState::Suspended;
        rows.set_entry(&row)
    });
    suspended.await;
}

/// Has an account be renewed with a token that lasts until `expires_at`.
pub async fn lasts_until(sanctum: &Sanctum, entry: EntryId, expires_at: u64) {
    renews(sanctum, entry).await;
    let made = kept(sanctum, move |rows, _| {
        let mut row = rows.entry(entry)?.expect("the credential is stored");
        row.expires_at = Some(expires_at);
        rows.set_entry(&row)
    });
    made.await;
}

/// Has an account be renewed as one that may do `scopes`.
pub async fn may_do(sanctum: &Sanctum, entry: EntryId, scopes: &[&str]) {
    renews(sanctum, entry).await;
    let scopes = scopes.iter().map(ToString::to_string).collect();
    let made = kept(sanctum, move |rows, _| {
        let mut row = rows.entry(entry)?.expect("the credential is stored");
        row.scopes = scopes;
        rows.set_entry(&row)
    });
    made.await;
}

/// Has a stored credential be called `name`.
pub async fn renames(sanctum: &Sanctum, entry: EntryId, name: &str) {
    let name = name.to_owned();
    let renamed = kept(sanctum, move |rows, _| {
        let mut row = rows.entry(entry)?.expect("the credential is stored");
        row.name = name;
        rows.set_entry(&row)
    });
    renamed.await;
}

/// Has a restore of the home hold a stored credential back.
pub async fn holds_back(sanctum: &Sanctum, entry: EntryId) {
    let held = kept(sanctum, move |rows, _| {
        let mut row = rows.entry(entry)?.expect("the credential is stored");
        row.state = crate::rows::EntryState::Suspended;
        rows.set_entry(&row)
    });
    held.await;
}

/// Ends a stored credential.
pub async fn revokes(sanctum: &Sanctum, entry: EntryId) {
    let revoked = kept(sanctum, move |rows, _| {
        let mut row = rows.entry(entry)?.expect("the credential is stored");
        row.state = crate::rows::EntryState::Revoked;
        rows.set_entry(&row)?;
        rows.drop_envelopes(entry)
    });
    revoked.await;
}

/// Has the standing answer `id` end at `until`.
pub async fn ends_at(sanctum: &Sanctum, id: &str, until: u64) {
    let id = id.to_owned();
    let ended = kept(sanctum, move |rows, _| {
        let mut answer = rows.answer_named(&id)?.expect("the answer stands");
        answer.until = Some(until);
        rows.put_answer(&answer)
    });
    ended.await;
}

/// Gives `more` answers like the standing answer `id`, each to a line of its
/// own, after it in the order they were given.
pub async fn gives_more(sanctum: &Sanctum, id: &str, more: usize) {
    let id = id.to_owned();
    let given = kept(sanctum, move |rows, _| {
        let answer = rows.answer_named(&id)?.expect("the answer stands");
        for nth in 1..=more {
            rows.put_answer(&crate::rows::AnswerRow {
                id: format!("{id}{nth:03}"),
                line: format!("{}{nth:03}", answer.line),
                about: format!("{}{nth:03}", answer.about),
                ..answer.clone()
            })?;
        }
        Ok(())
    });
    given.await;
}

/// Gives `definition`, which is `person`'s, all that it names of their vault, as their
/// signature for it does.
pub async fn defined(sanctum: &Sanctum, person: PersonId, definition: &Definition) {
    let definition = definition.clone();
    let given = kept(sanctum, move |rows, now| {
        let athanor = rows.athanor_of(person)?.expect("they have an athanor").id;
        let given = crate::deck::given_to(rows, athanor, &definition);
        let given = given.expect("each fits it");
        let given = crate::deck::gives(rows, athanor, &definition, given, now);
        given.expect("its answers are written");
        Ok(())
    });
    given.await;
}

/// Has `many` tool servers have `entry` that are gone themselves, by turns sent with
/// their requests and shown to them, as it stands.
pub async fn gives_to(sanctum: &Sanctum, entry: EntryId, many: usize, about: &str) {
    let about = about.to_owned();
    let given = kept(sanctum, move |rows, _| {
        let row = rows.entry(entry)?.expect("the credential is stored");
        let bound = crate::deck::bound(&row).ok();
        for nth in 0..many {
            let kind = if nth % 2 == 0 { "credential" } else { "secret" };
            rows.put_answer(&crate::rows::AnswerRow {
                id: format!("ans_{nth:044x}"),
                athanor: row.athanor,
                caller: Some(crate::rows::Grantee::one(Digest::of(
                    format!("s{nth}").as_bytes(),
                ))),
                line: format!("{kind}:{entry}:{nth}"),
                kind: kind.to_owned(),
                entry: Some(entry),
                share: None,
                thread: None,
                audience_rev: None,
                bound,
                named: format!("Tool server s{nth}"),
                about: about.clone(),
                until: None,
                definition: Some(format!("toolserver:s{nth}")),
            })?;
        }
        Ok(())
    });
    given.await;
}

/// How many standing answers the rows of `person`'s athanor hold, whether or
/// not they still do.
pub async fn answers_kept(sanctum: &Sanctum, person: PersonId) -> usize {
    let held = kept(sanctum, move |rows, _| {
        let athanor = rows.athanor_of(person)?.expect("they have an athanor");
        Ok(rows.answers_after(athanor.id, "", 0, usize::MAX)?.len())
    });
    held.await
}

/// Has each of `person`'s standing answers whose line begins as `from` be to
/// the line that begins as `to` instead, as one that was given before what it
/// is to was declared otherwise.
pub async fn stood(sanctum: &Sanctum, person: PersonId, from: &'static str, to: &'static str) {
    let changed = kept(sanctum, move |rows, _| {
        let athanor = rows.athanor_of(person)?.expect("they have an athanor");
        for answer in rows.answers_after(athanor.id, "", 0, usize::MAX)? {
            let Some(rest) = answer.line.strip_prefix(from) else {
                continue;
            };
            let line = format!("{to}{rest}");
            rows.drop_answer(&answer)?;
            rows.put_answer(&crate::rows::AnswerRow { line, ..answer })?;
        }
        Ok(())
    });
    changed.await;
}

/// Has a paired chat allow once, or not.
pub async fn allows_once(sanctum: &Sanctum, channel: StandingId, allows: bool) {
    let enabled = kept(sanctum, move |rows, _| {
        let mut row = rows.channel(channel)?.expect("the chat is paired");
        row.allow_once = allows;
        rows.set_channel(&row)
    });
    enabled.await;
}

/// A chat of `person`'s that acts for them, whose token is its own id.
pub async fn chat_of(sanctum: &Sanctum, person: PersonId) -> StandingId {
    let made = kept(sanctum, move |rows, now| {
        let athanor = rows.athanor_of(person)?.expect("they have an athanor");
        let id = StandingId::mint(now, numbered(2));
        chat(rows, now, (id, athanor.id), "Another chat app")?;
        Ok(id)
    });
    made.await
}

/// Gives `person` as many chats that call with a token as `number` says,
/// each by its own id.
pub async fn chats_of(sanctum: &Sanctum, person: PersonId, number: u64) {
    let made = kept(sanctum, move |rows, now| {
        let athanor = rows.athanor_of(person)?.expect("they have an athanor").id;
        for nth in 0..number {
            let drawn = crate::entropy::bytes().expect("a machine draws bytes");
            let id = StandingId::mint(now, drawn);
            chat(rows, now, (id, athanor), &format!("Chat app {nth}"))?;
        }
        Ok(())
    });
    made.await;
}

/// Puts a chat that calls with a token in the rows, whose token is its own
/// id.
fn chat(
    rows: &RowsMut<'_, '_>,
    now: u64,
    (id, athanor): (StandingId, AthanorId),
    label: &str,
) -> crate::rows::Kept<()> {
    rows.add_standing(&StandingRow {
        id,
        athanor,
        kind: StandingKind::Channel,
        state: StandingState::Active,
        signing: None,
        rev: 1,
        made_at: now,
    })?;
    rows.add_channel(&ChannelRow {
        standing: id,
        athanor,
        allow_once: false,
        by: Carried::Token {
            label: label.to_owned(),
            hash: Digest::of(id.to_string().as_bytes()),
        },
    })
}

/// One field of a credential, as it was disclosed: which, at which of its
/// revisions, and which field.
pub type Shown = (EntryId, u64, String);

/// What the rows say was disclosed to `to`.
pub async fn disclosed(sanctum: &Sanctum, to: Reader) -> Vec<Shown> {
    let rows = kept(sanctum, move |rows, _| {
        rows.disclosures_to(&crate::cards::recipient(&to))
    });
    let shown = rows.await.into_iter();
    shown
        .map(|row| (row.entry, row.revision, row.field))
        .collect()
}

/// The credential `allowed` has attached, if any.
pub fn attached(allowed: &Allowed) -> Option<EntryId> {
    let held = allowed.credential.as_ref();
    held.map(|held| held.binding.entry)
}

/// The same, and what it lets `to` be shown.
pub fn lets(allowed: Allowed, to: Reader) -> (Option<EntryId>, Option<Shown>) {
    let attached = attached(&allowed);
    let shown = allowed.disclosure.and_then(|it| it.take(&to));
    let shown = shown.map(|(held, field)| (held.binding.entry, held.binding.revision, field));
    (attached, shown)
}
