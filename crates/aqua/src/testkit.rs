// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Aqua for a screen's or a bridge's tests: threads in memory, behind the
//! handlers a home has.

use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{
    AthanorTx, Delivery, Lane, ReadTx, Record, Row, ScopedRead, ScopedTx, Store, StoreError,
    WriteTx,
};
use prima::canvas::Pointing;
use prima::op::Projected;
use prima::task::BoxFuture;
use prima::{
    CardId, MessageId, PersonId, Refusal, ScopeId, ScopeSet, Seq, StandingId, ThreadId, ThreadRef,
    TileId, TurnId,
};
use sanctum::testing::{Listed, numbered};
use sanctum::{Admitted, CallKey, Event, Grant, Repeat, Sanctum, Source};

use canvas::Canvas;

use crate::Aqua;
use crate::ops::thread::{Author, Lists, PostedMessage, Thread, ThreadEvent, ThreadKind};
use crate::ops::{
    MessageAttachment, MessageAttachmentAnswer, MessageHandlers, MessageSend, MessageSendAnswer,
    ThreadChanges, ThreadCreate, ThreadCreateAnswer, ThreadEvents, ThreadHandlers, ThreadList,
    ThreadListAnswer, ThreadSeen, ThreadSeenAnswer, ThreadStop, ThreadStopAnswer, ThreadUnread,
    ThreadUnreadAnswer, ThreadUpdate, ThreadUpdateAnswer,
};
use crate::tables::{
    ADD_REVISION, AquaTables, CREW_AT, CREW_HEAD, CREW_ONE, CrewRow, DROP_ROLE, HeadRow, SET_CREW,
    TURN, TurnRow, integer,
};

/// All that an Aqua nobody changed is offered of `catalog`, whoever it is, as a program
/// is told it, asked alone or `beside` a shared thread.
pub fn offered_to_programs(catalog: &prima::Catalog, beside: bool) -> Vec<opus::BrainTool> {
    let tools = crate::brain::offered(catalog, &crate::crew::unwritten().tools, beside);
    let told = crate::brain::told(catalog, &tools, beside);
    crate::brain::for_program(&told).unwrap()
}

/// The canvases of `sanctum`'s threads, where nobody has a file to bring in.
pub fn canvas(sanctum: &Arc<Sanctum>) -> Arc<Canvas> {
    Arc::new(Canvas::new(
        sanctum.clone(),
        Arc::new(canvas::testkit::FakeFiles::default()),
        Arc::new(crate::ports::Threads),
        Arc::new(sanctum::testing::NoQuota),
    ))
}

/// Hands the consumer `name` of `aqua` the next record it is owed, as the
/// home does when it is open, and answers what came of it.
pub async fn delivers(aqua: &Aqua, name: &str) -> Result<Delivery, StoreError> {
    crate::consumers::deliver(&aqua.engine, aqua.shipped.clone(), name).await
}

/// What read a thread's tiles in such a home as `BEFORE_TILES` makes.
pub const TILES_READ_BEFORE: &str = "card.list";

/// What makes the file of a closed home one that was left before what an Aqua
/// puts in a thread was called a tile.
pub const BEFORE_TILES: &str = "
    PRAGMA ignore_check_constraints = ON;
    UPDATE aqua_turns SET state = replace(state, ',\"beside\":',
        ',\"thread_kind\":\"workspace\",\"beside\":');
    DROP INDEX aqua_crew_is_aqua;
    ALTER TABLE aqua_crew DROP COLUMN is_aqua;
    DROP INDEX aqua_turns_answered;
    ALTER TABLE aqua_turns DROP COLUMN called;
    ALTER TABLE aqua_turns DROP COLUMN as_aqua;
    ALTER TABLE aqua_messages DROP COLUMN called;
    ALTER TABLE aqua_messages DROP COLUMN as_aqua;
    ALTER TABLE aqua_messages DROP COLUMN unbegun;
    ALTER TABLE aqua_crew_revisions DROP COLUMN title;
    ALTER TABLE aqua_turns DROP COLUMN thinks_with;
    ALTER TABLE aqua_turns ADD COLUMN settled_call TEXT;
    ALTER TABLE aqua_turns ADD COLUMN settled_allowed INTEGER;
    UPDATE aqua_turns SET (settled_call, settled_allowed) = (
        SELECT json_extract(it.value, '$.call.id'), json_extract(it.value, '$.settled') = 'allowed'
        FROM json_each(aqua_turns.state, '$.pending') it
        WHERE json_extract(it.value, '$.settled') IS NOT NULL
    ) WHERE is_settled = 1;
    ALTER TABLE aqua_turns DROP COLUMN is_settled;
    UPDATE aqua_turns SET state = replace(replace(replace(state,
        '\",\"settled\":\"allowed\"}', '\"}'), '\",\"settled\":\"denied\"}', '\"}'),
        '\",\"settled\":\"unanswered\"}', '\"}');
    ALTER TABLE aqua_turns DROP COLUMN began_with;
    ALTER TABLE aqua_turns DROP COLUMN brain_missed;
    ALTER TABLE aqua_settled DROP COLUMN record;
    ALTER TABLE aqua_settled ADD COLUMN allowed INTEGER NOT NULL DEFAULT 0;
    UPDATE aqua_settled SET allowed = settled_as = 'allowed';
    ALTER TABLE aqua_settled DROP COLUMN settled_as;
    UPDATE aqua_steps SET decision = 'put_cards' WHERE decision = 'put_tiles';
    UPDATE aqua_messages SET body = replace(replace(replace(body, ' T', ' C'), '/T', '/C'),
        'with tile.list.', 'with card.list.')
    WHERE surface = 'tile' AND body GLOB '*Read what they say with tile.list.';
    UPDATE aqua_messages SET surface = 'card' WHERE surface = 'tile';
    UPDATE aqua_tiles
    SET tile_id = replace(tile_id, 'til_', 'tcd_'),
        inside = replace(inside, 'til_', 'tcd_'),
        follows = replace(follows, 'til_', 'tcd_');
    ALTER TABLE aqua_tiles RENAME COLUMN tile_id TO card_id;
    ALTER TABLE aqua_tiles RENAME TO aqua_cards;
    UPDATE aqua_crew_revisions SET tools = replace(tools, 'tile.list', 'card.list')
    WHERE tools IS NOT NULL;
    UPDATE aqua_turns SET state = replace(replace(replace(replace(replace(replace(state,
        'put_tiles', 'put_cards'), 'tile_kind', 'card_kind'), 'tile.list', 'card.list'),
        '\"tiles\"', '\"cards\"'), '\"tile\"', '\"card\"'), 'til_', 'tcd_');
    ALTER TABLE aqua_crew_revisions DROP COLUMN avatar;
    DELETE FROM migrations WHERE domain = 'aqua_' AND number >= 12;
";

/// What makes that one, in its turn, one that was left before a message and a
/// turn said by which right they were asked for.
pub const BEFORE_RIGHTS: &str = "
    DROP TABLE aqua_seen;
    ALTER TABLE aqua_messages DROP COLUMN zone;
    ALTER TABLE aqua_messages DROP COLUMN standing_rev;
    ALTER TABLE aqua_turns DROP COLUMN standing_rev;
    ALTER TABLE aqua_turns DROP COLUMN began_after;
    DELETE FROM migrations WHERE domain = 'aqua_' AND number >= 9;
";

/// Has `aqua.standing` or `aqua.seat`, by its name, give up on the next record it
/// is owed.
pub async fn gives_up(aqua: &Aqua, name: &str) -> Seq {
    crate::consumers::gives_up(&aqua.engine, name).await
}

/// Takes over every turn of `aqua`'s home that goes on and that nobody
/// carries, as a home that opens does.
pub async fn recovers(aqua: &Aqua) {
    aqua.engine.recovers().await;
}

/// Why the turn `turn` of these rows ended, as its row says it. None for
/// one that goes on, or that there is not.
pub fn ended(rows: &impl ScopedRead, turn: TurnId) -> Result<Option<String>, Refusal> {
    let id = turn.to_string();
    let row: Option<TurnRow> = rows.one(TURN, [("turn", arca::Value::Text(&id))])?;
    Ok(row.and_then(|turn| crate::turns::ended(&turn.state.phase).map(str::to_owned)))
}

/// The picture each step of `turn` looked at, of those that did, as its row
/// has it, and the turn's state as its own does.
pub fn pictures(
    rows: &impl ScopedRead,
    turn: TurnId,
) -> Result<(Vec<aqua_core::Picture>, String), Refusal> {
    let id = turn.to_string();
    let of = [("turn", arca::Value::Text(&id))];
    let steps: Vec<PictureRow> = rows.many(crate::tables::STEPS, of)?;
    let state: Option<TurnRow> = rows.one(TURN, of)?;
    let state = state.map(|turn| crate::tables::json(&turn.state));
    let looked = steps.into_iter().filter_map(|it| it.0).collect();
    Ok((looked, state.transpose()?.unwrap_or_default()))
}

struct PictureRow(Option<aqua_core::Picture>);

impl Record for PictureRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let picture = row.unless_null("picture", || {
            serde_json::from_str(row.text("picture")?).map_err(|_| StoreError::Internal)
        });
        picture.map(Self)
    }
}

/// How a step of a turn stands, by its decision.
struct OutcomeRow(String, String);

impl Record for OutcomeRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(
            row.text("decision")?.to_owned(),
            row.text("outcome")?.to_owned(),
        ))
    }
}

/// How each step of `turn` stands, the first first.
pub fn outcomes(rows: &impl ScopedRead, turn: TurnId) -> Result<Vec<(String, String)>, Refusal> {
    let id = turn.to_string();
    let steps: Vec<OutcomeRow> =
        rows.many(crate::tables::STEPS, [("turn", arca::Value::Text(&id))])?;
    Ok(steps.into_iter().map(|it| (it.0, it.1)).collect())
}

/// What each message of `thread` was written from, the oldest first.
pub fn sources(rows: &impl ScopedRead, thread: ThreadRef) -> Result<Vec<ScopeSet>, Refusal> {
    let mut said = crate::messages::latest(rows, thread, 1_000)?;
    said.reverse();
    Ok(said.into_iter().map(|it| it.source_scopes).collect())
}

/// Whether how `card` was settled is kept for a call that has not said yet
/// that it waits there.
pub fn settled_early(rows: &impl ScopedRead, card: CardId) -> Result<bool, Refusal> {
    let id = card.to_string();
    let kept: Option<crate::tables::SettledRow> =
        rows.one(crate::tables::SETTLED, [("card", arca::Value::Text(&id))])?;
    Ok(kept.is_some())
}

/// What each tile of `thread` was written from, in the order they were
/// put there.
pub fn tile_sources(rows: &impl ScopedRead, thread: ThreadRef) -> Result<Vec<ScopeSet>, Refusal> {
    let placed = crate::tiles::Tiles::after(rows, thread, Seq(0), 1_000)?;
    Ok(placed.into_iter().map(|it| it.source_scopes).collect())
}

/// A tile as it was put: its id, what it is called and its revision.
pub type PutTile = (TileId, String, u64);

/// Puts the tiles of `args`, those of a call of `put_tiles`, in `thread` as
/// `by` would, written from `read`. Otherwise why nothing was put, in a word.
/// With either, what whoever is told of it has read by that.
pub fn put_tiles(
    rows: &impl arca::ScopedTx,
    thread: ThreadRef,
    by: (PersonId, TurnId, Option<StandingId>),
    args: &str,
    read: &ScopeSet,
) -> Result<(Result<Vec<PutTile>, String>, ScopeSet), Refusal> {
    let call = aqua_core::ToolCall {
        id: aqua_core::CallId("c1".to_owned()),
        operation: aqua_core::PUT_TILES.to_owned(),
        args: args.to_owned(),
        provider: None,
    };
    let edits = match aqua_core::parse(&call) {
        Ok(aqua_core::Parsed::Put { tiles, .. }) => tiles,
        Ok(_) => return Ok((Err("another tool".to_owned()), ScopeSet::new())),
        Err(why) => return Ok((Err(why.reason.as_str().to_owned()), ScopeSet::new())),
    };
    let (put, told) = crate::tiles::Tiles::put(rows, thread, by, &edits, read)?;
    let put = match put {
        crate::tiles::Put::Done(tiles) => {
            let tiles = tiles.into_iter();
            Ok(tiles.map(|it| (it.tile, it.key, it.revision)).collect())
        }
        crate::tiles::Put::Stale { at, revision, .. } => Err(format!("{at}: stale at {revision}")),
        crate::tiles::Put::Refused { at, why } => Err(format!("{at}: {}", why.reason.as_str())),
    };
    Ok((put, told))
}

/// The first message of today's Daily thread of the athanor `grant` is of.
pub fn daily_message<'x>(
    tx: &WriteTx<'x>,
    grant: &arca::AthanorGrant<'x>,
) -> Result<MessageId, Refusal> {
    let rows = tx.athanor(grant);
    let thread = crate::threads::Threads::daily(&rows, rows.now())?;
    let mut said = crate::messages::latest(&rows, ThreadRef::Own(thread), 1_000)?;
    let first = said.pop().ok_or(crate::threads::NO_THREAD)?;
    Ok(first.id)
}

/// The first message of the shared thread `seat` is of.
pub fn shared_message<'x>(
    tx: &WriteTx<'x>,
    seat: &arca::SeatCheck<'x>,
) -> Result<MessageId, Refusal> {
    let (rows, thread) = (tx.shared(seat), ThreadRef::Shared(seat.thread()));
    let mut said = crate::messages::latest(&rows, thread, 1_000)?;
    let first = said.pop().ok_or(crate::threads::NO_THREAD)?;
    Ok(first.id)
}

/// Aqua's tables as its first four migrations leave a home, whose crew has
/// files as well, and the bytes of each.
enum Older {}

impl arca::Domain for Older {
    const PREFIX: &'static str = "aqua_";
    const AFTER: &'static [&'static str] = <AquaTables as arca::Domain>::AFTER;
    const MIGRATIONS: &'static [arca::Migration] = &[];
    const TABLES: &'static [arca::Table] = <AquaTables as arca::Domain>::TABLES;
    const BLOBS: &'static [arca::BlobColumn] = &[arca::BlobColumn {
        table: "aqua_crew_revisions",
        digest: "digest",
        holder: "holder",
    }];
    const SEARCH: &'static [arca::SearchIndex] = &[];
}

arca::statements! { Older;
    ADD_FILE = insert aqua_crew (name, kind, revision, retired, shipped, at);
    ADD_BYTES = insert aqua_crew_revisions (name, revision, digest, holder, size, content, at);
}

/// The columns that later migrations give a table those leave.
const ADDED_SINCE: [&str; 19] = [
    "stopped_at",
    "waits",
    "record",
    "brain_program",
    "brain_began",
    "handed_out",
    "standing_rev",
    "began_after",
    "settled_as",
    "avatar",
    "is_settled",
    "began_with",
    "brain_missed",
    "thinks_with",
    "is_aqua",
    "called",
    "as_aqua",
    "unbegun",
    "r.title",
];

/// A table that a later migration makes.
const MADE_SINCE: &str = "aqua_seen";

/// A table that a later migration names otherwise, and its name before.
const NAMED_SINCE: (&str, &str) = ("aqua_tiles", "aqua_cards");

/// Whether `statement` is of the tables as those migrations leave them.
fn is_of_older(statement: &arca::Statement) -> bool {
    let says: Vec<&str> = match statement.shape {
        arca::Shape::Query { sql } => vec![sql],
        arca::Shape::Search { condition, .. } | arca::Shape::Delete { condition, .. } => {
            vec![condition]
        }
        arca::Shape::Insert { table, columns } => [&[table][..], columns].concat(),
        arca::Shape::Update {
            table,
            set,
            condition,
        } => vec![table, set, condition],
    };
    // A revision of the crew was not called anything.
    if matches!(statement.shape, arca::Shape::Insert { table, .. } if table == "aqua_crew_revisions")
    {
        return false;
    }
    let names = |column: &str| says.iter().any(|it| it.contains(column));
    let since = [MADE_SINCE, NAMED_SINCE.0];
    !ADDED_SINCE.into_iter().chain(since).any(names)
}

/// This crate's domain as those migrations leave it.
pub fn older() -> arca::DomainSpec {
    let now = crate::DOMAIN;
    let statements = now.statements.iter().copied().filter(is_of_older);
    let its_own = <Older as arca::Statements>::ALL.iter().copied();
    let tables = now.tables.iter().copied();
    let tables = tables.filter(|table| table.name != MADE_SINCE);
    let tables = tables.map(|table| match table.name == NAMED_SINCE.0 {
        true => arca::Table {
            name: NAMED_SINCE.1,
            ..table
        },
        false => table,
    });
    arca::DomainSpec {
        migrations: &now.migrations[..4],
        tables: tables.collect::<Vec<_>>().leak(),
        blobs: [now.blobs, <Older as arca::Domain>::BLOBS].concat().leak(),
        statements: statements.chain(its_own).collect::<Vec<_>>().leak(),
        ..now
    }
}

/// Who the Aqua of a test's people is, until a test says otherwise.
pub const FIRST: &str = "first";

/// Adds `FIRST` to the crew, who thinks with a model that OpenAI's reagent asks,
/// unless they are there, and has them be the Aqua of these rows if nobody is.
pub fn has_first(rows: &AthanorTx<'_, '_>) -> Result<(), Refusal> {
    let args = crate::ops::CrewSetArgs {
        avatar: None,
        brain: Some(crate::ops::crew::Brain::Model(crate::ops::crew::Model {
            model: "m-0".to_owned(),
            reagent: "r:local.openai".to_owned(),
        })),
        in_use: None,
        name: FIRST.to_owned(),
        release: None,
        retired: None,
        seen: 0,
        text: None,
        title: Some("First".to_owned()),
        tools: None,
    };
    crate::Crew::set(rows, &args, None, |_| Ok(None))?;
    if crate::Crew::is_aqua(rows)?.is_none() {
        let args = crate::ops::CrewMakeAquaArgs {
            name: FIRST.to_owned(),
            was: None,
        };
        crate::Crew::make_aqua(rows, &args)?;
    }
    Ok(())
}

/// Has the person's Aqua be nobody of their crew.
pub fn aqua_is_nobody(rows: &AthanorTx<'_, '_>) -> Result<(), Refusal> {
    rows.run(DROP_ROLE, ())?;
    Ok(())
}

/// Has `name` of the crew be at a revision that is there, and of which no row
/// can be read.
pub fn crew_is_garbled(rows: &AthanorTx<'_, '_>, name: &str) -> Result<(), Refusal> {
    let garbled = ("revision", arca::Value::Integer(-1));
    let row = [
        ("name", arca::Value::Text(name)),
        garbled,
        ("title", arca::Value::Null),
        ("text", arca::Value::Text("")),
        ("tools", arca::Value::Null),
        ("brain", arca::Value::Null),
        ("content", arca::Value::Text("")),
        ("at", integer(1)),
    ];
    rows.run(ADD_REVISION, row)?;
    let head = [
        ("name", arca::Value::Text(name)),
        garbled,
        ("retired", integer(0)),
        ("shipped", arca::Value::Null),
        ("offered", arca::Value::Null),
        ("at", integer(1)),
    ];
    rows.run(SET_CREW, head)?;
    Ok(())
}

/// Has `name` of the crew be at `revision`, whether or not that is there.
pub fn crew_is_at(rows: &AthanorTx<'_, '_>, name: &str, revision: u64) -> Result<(), Refusal> {
    let name = ("name", arca::Value::Text(name));
    let head: Option<HeadRow> = rows.one(CREW_HEAD, [name])?;
    let row = [
        name,
        ("revision", integer(revision)),
        ("retired", integer(head.is_some_and(|it| it.retired).into())),
        ("shipped", arca::Value::Null),
        ("offered", arca::Value::Null),
        ("at", integer(1)),
    ];
    rows.run(SET_CREW, row)?;
    Ok(())
}

/// Keeps what is `staged` as the file `path` of the crew, as a home of those
/// tables did.
pub fn keeps_file(
    rows: &AthanorTx<'_, '_>,
    path: &str,
    (staged, charge): (arca::StagedBlob, arca::Charge),
) -> Result<(), Refusal> {
    let (name, held_by) = (format!("files/{path}"), format!("aqua.crew:files/{path}:1"));
    let digest = staged.blob().digest.to_string();
    let (name, digest) = (arca::Value::Text(&name), arca::Value::Text(&digest));
    let at = arca::Value::Integer(1);
    let file = [
        ("name", name),
        ("kind", arca::Value::Text("file")),
        ("revision", arca::Value::Integer(1)),
        ("retired", arca::Value::Integer(0)),
        ("shipped", digest),
        ("at", at),
    ];
    rows.run(ADD_FILE, file)?;
    let bytes = [
        ("name", name),
        ("revision", arca::Value::Integer(1)),
        ("digest", digest),
        ("holder", arca::Value::Text(&held_by)),
        ("size", integer(staged.blob().size)),
        ("content", digest),
        ("at", at),
    ];
    rows.run(ADD_BYTES, bytes)?;
    rows.publish_blob(staged, arca::HolderId(held_by), charge)?;
    Ok(())
}

/// One of the crew at a revision: how it stands among what was shipped.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Stands {
    pub revision: u64,
    /// What it is told.
    pub content: String,
    /// Whether it is as a release brought it.
    pub is_shipped: bool,
    /// What a release brought beside what its person changed.
    pub offered: Option<String>,
}

/// How `name` stands: the soul, the rules or a member.
pub fn stands(rows: &impl ScopedRead, name: &str) -> Result<Option<Stands>, Refusal> {
    let name = arca::Value::Text(name);
    let Some(row) = rows.one::<_, CrewRow>(CREW_ONE, [("name", name)])? else {
        return Ok(None);
    };
    let offered = match row.offered {
        Some(at) => {
            let at = [("name", name), ("revision", crate::tables::integer(at))];
            rows.one::<_, CrewRow>(CREW_AT, at)?.map(|row| row.text)
        }
        None => None,
    };
    Ok(Some(Stands {
        revision: row.revision,
        is_shipped: row.shipped.as_ref() == Some(&row.content),
        content: row.text,
        offered,
    }))
}

/// Where a thread's rows would be: in its person's scope, or in one of its
/// own when it is shared. The same id in two people's scopes is two threads.
type Place = (ScopeId, ThreadRef);

#[derive(Default)]
struct Kept {
    threads: BTreeMap<Place, Vec<ThreadEvent>>,
    /// How many messages there are in all of them.
    posted: u64,
    /// The threads each person made, by their scope.
    made: BTreeMap<ScopeId, Vec<Thread>>,
    /// What each keyed call was answered.
    sent: BTreeMap<CallKey, MessageSendAnswer>,
    created: BTreeMap<CallKey, ThreadId>,
    replies: VecDeque<String>,
}

/// Threads a test reads and writes. Each message is answered at once with
/// the next reply of the script, or not at all.
///
/// A call is held to its right as Aqua's own is: it acts, and reads what it
/// did, in a transaction of its home that it can still enter.
#[derive(Clone)]
pub struct ScriptedThreads {
    store: Store,
    kept: Arc<Mutex<Kept>>,
}

/// The one Daily thread of `person`.
pub fn daily(person: PersonId) -> ThreadId {
    let text = person
        .to_string()
        .replacen(PersonId::PREFIX, ThreadId::PREFIX, 1);
    ThreadId::parse(&text).expect("an id under another prefix is an id")
}

impl ScriptedThreads {
    /// Those of `sanctum`'s home, whose Gate lets their calls through.
    pub fn new(sanctum: &Sanctum) -> Self {
        Self {
            store: sanctum.store().clone(),
            kept: Arc::default(),
        }
    }

    fn kept(&self) -> MutexGuard<'_, Kept> {
        self.kept.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn replies(self, body: &str) -> Self {
        self.kept().replies.push_back(body.to_owned());
        self
    }

    fn posted(
        kept: &mut Kept,
        place: Place,
        author: Author,
        body: String,
        pointing: Option<Pointing>,
    ) -> (MessageId, Seq) {
        let id = MessageId::mint(1, numbered(kept.posted));
        kept.posted += 1;
        let events = kept.threads.entry(place).or_default();
        events.push(ThreadEvent::Message(PostedMessage {
            at: 0,
            attachments: None,
            author,
            body,
            id,
            by: None,
            waits: None,
            pointing,
        }));
        (id, Seq(events.len() as u64))
    }

    /// Posts what `call` says, and the answer to it, if it still may in `tx`.
    fn sends(
        &self,
        tx: &WriteTx<'_>,
        call: &Admitted<MessageSend>,
    ) -> Result<MessageSendAnswer, Refusal> {
        crate::messages::may_point(call)?;
        let (person, args) = (call.person(), call.args());
        let thread = match (args.thread, args.aside.unwrap_or(false)) {
            // To their own Aqua, beside a thread they sit in.
            (Some(ThreadRef::Shared(shared)), true) => {
                drop(call.seat(tx, shared)?);
                ThreadRef::Own(daily(person))
            }
            (thread, _) => thread.unwrap_or(ThreadRef::Own(daily(person))),
        };
        let scope = match thread {
            ThreadRef::Own(_) => tx.athanor(&call.enter(tx)?).scope(),
            ThreadRef::Shared(shared) => tx.shared(&call.seat(tx, shared)?).scope(),
        };
        let place = (scope, thread);
        let mut kept = self.kept();
        let author = Author::Person(person);
        let (body, pointing) = (args.body.clone(), args.pointing.clone());
        let (message, seq) = Self::posted(&mut kept, place, author, body, pointing);
        // Nobody's Aqua answers in a shared thread.
        let reply = match thread {
            ThreadRef::Own(_) => kept.replies.pop_front(),
            ThreadRef::Shared(_) => None,
        };
        if let Some(reply) = reply {
            Self::posted(&mut kept, place, Author::Aqua(person), reply, None);
        }
        let answer = MessageSendAnswer::Sent {
            message,
            seq: seq.0,
            thread,
        };
        if let Some(key) = call.key() {
            kept.sent.insert(key.clone(), answer.clone());
        }
        Ok(answer)
    }
}

impl MessageHandlers for ScriptedThreads {
    fn attachment(
        &self,
        call: Admitted<MessageAttachment>,
    ) -> BoxFuture<'_, Result<MessageAttachmentAnswer, Refusal>> {
        // Nothing here is kept with a file.
        let looked = move |tx: &ReadTx<'_>| {
            match call.args().thread {
                ThreadRef::Own(_) => drop(call.enter(tx)?),
                ThreadRef::Shared(thread) => drop(call.seat(tx, thread)?),
            }
            Err(crate::messages::NO_ATTACHMENT)
        };
        Box::pin(self.store.read(looked))
    }

    fn send(
        &self,
        call: Admitted<MessageSend>,
    ) -> BoxFuture<'_, Result<MessageSendAnswer, Refusal>> {
        let threads = self.clone();
        let sent = move |tx: &WriteTx<'_>| threads.sends(tx, &call);
        Box::pin(self.store.write(Lane::Normal, sent))
    }

    fn send_repeat(
        &self,
        call: Repeat<MessageSend>,
    ) -> BoxFuture<'_, Result<MessageSendAnswer, Refusal>> {
        let threads = self.clone();
        let answered = move |tx: &ReadTx<'_>| {
            let scope = call.read(tx)?.scope();
            let kept = threads.kept();
            let answered = kept.sent.get(call.key()).filter(|answered| {
                let MessageSendAnswer::Sent { thread, .. } = answered;
                kept.threads.contains_key(&(scope, *thread))
            });
            let answered = answered.cloned();
            answered.ok_or(Repeat::<MessageSend>::unanswerable())
        };
        Box::pin(self.store.read(answered))
    }
}

impl ThreadHandlers for ScriptedThreads {
    fn create(
        &self,
        call: Admitted<ThreadCreate>,
    ) -> BoxFuture<'_, Result<ThreadCreateAnswer, Refusal>> {
        let threads = self.clone();
        let created = move |tx: &WriteTx<'_>| {
            let scope = tx.athanor(&call.enter(tx)?).scope();
            let mut kept = threads.kept();
            let made = kept.made.values().map(Vec::len).sum::<usize>() as u64;
            let id = ThreadId::mint(2, numbered(made));
            let args = call.args();
            let thread = Thread {
                archived: false,
                at: 0,
                day: None,
                id,
                kind: match args.member {
                    None => ThreadKind::Workspace,
                    Some(_) => ThreadKind::Crew,
                },
                member: args.member.clone(),
                retired: None,
                title: args.title.clone(),
            };
            kept.made.entry(scope).or_default().push(thread);
            if let Some(key) = call.key() {
                kept.created.insert(key.clone(), id);
            }
            Ok(ThreadCreateAnswer::Created { thread: id })
        };
        Box::pin(self.store.write(Lane::Normal, created))
    }

    fn create_repeat(
        &self,
        call: Repeat<ThreadCreate>,
    ) -> BoxFuture<'_, Result<ThreadCreateAnswer, Refusal>> {
        let threads = self.clone();
        let answered = move |tx: &ReadTx<'_>| {
            // It is theirs to read, or nothing is answered again.
            call.read(tx)?;
            let made = threads.kept().created.get(call.key()).copied();
            let thread = made.ok_or(Repeat::<ThreadCreate>::unanswerable())?;
            Ok(ThreadCreateAnswer::Created { thread })
        };
        Box::pin(self.store.read(answered))
    }

    fn list(&self, call: Admitted<ThreadList>) -> BoxFuture<'_, Result<ThreadListAnswer, Refusal>> {
        let threads = self.clone();
        let listed = move |tx: &ReadTx<'_>| {
            let scope = tx.athanor(&call.enter(tx)?).scope();
            let archived = call.args().archived.unwrap_or(false);
            let made = threads.kept().made.get(&scope).cloned().unwrap_or_default();
            let mut found: Vec<_> = made
                .into_iter()
                .filter(|it| it.archived == archived)
                .collect();
            found.reverse();
            Ok(ThreadListAnswer::Threads {
                next: None,
                threads: found,
            })
        };
        Box::pin(self.store.read(listed))
    }

    fn update(
        &self,
        call: Admitted<ThreadUpdate>,
    ) -> BoxFuture<'_, Result<ThreadUpdateAnswer, Refusal>> {
        let threads = self.clone();
        let updated = move |tx: &WriteTx<'_>| {
            let scope = tx.athanor(&call.enter(tx)?).scope();
            let args = call.args();
            let mut kept = threads.kept();
            let made = kept.made.entry(scope).or_default();
            let thread = made.iter_mut().find(|it| it.id == args.thread);
            let thread = thread.ok_or(Refusal::new(
                prima::Class::NotFound,
                prima::Reason::new("thread_not_found"),
                "There is no such thread.",
            ))?;
            if let Some(title) = &args.title {
                thread.title.clone_from(title);
            }
            thread.archived = args.archived.unwrap_or(thread.archived);
            Ok(ThreadUpdateAnswer::Updated {
                thread: thread.clone(),
            })
        };
        Box::pin(self.store.write(Lane::Normal, updated))
    }

    fn stop(&self, call: Admitted<ThreadStop>) -> BoxFuture<'_, Result<ThreadStopAnswer, Refusal>> {
        // Every answer lands with its message, so nothing is ever going on.
        let stopped = move |tx: &WriteTx<'_>| {
            drop(call.enter(tx)?);
            Ok(ThreadStopAnswer::Idle {})
        };
        Box::pin(self.store.write(Lane::Normal, stopped))
    }

    fn stop_repeat(
        &self,
        call: Repeat<ThreadStop>,
    ) -> BoxFuture<'_, Result<ThreadStopAnswer, Refusal>> {
        Box::pin(self.store.read(move |tx| {
            call.read(tx)?;
            Ok(ThreadStopAnswer::Idle {})
        }))
    }

    /// Nothing that is scripted is news.
    fn unread(
        &self,
        call: Admitted<ThreadUnread>,
    ) -> BoxFuture<'_, Result<ThreadUnreadAnswer, Refusal>> {
        let read = move |tx: &ReadTx<'_>| {
            drop(call.enter(tx)?);
            Ok(ThreadUnreadAnswer::Unread {
                more: false,
                threads: Vec::new(),
            })
        };
        Box::pin(self.store.read(read))
    }

    fn seen(&self, call: Admitted<ThreadSeen>) -> BoxFuture<'_, Result<ThreadSeenAnswer, Refusal>> {
        let read = move |tx: &ReadTx<'_>| {
            match call.args().thread {
                ThreadRef::Shared(thread) => drop(call.seat(tx, thread)?),
                ThreadRef::Own(_) => drop(call.enter(tx)?),
            }
            Ok(ThreadSeenAnswer::Seen {})
        };
        Box::pin(self.store.read(read))
    }

    /// Whoever scripts what is said hears of no list.
    fn changes(
        &self,
        grant: Grant<ThreadChanges>,
        _after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<Projected<Lists>>>, Refusal>> {
        let read = move |tx: &ReadTx<'_>| {
            grant.read(tx)?;
            Ok(Source::new(Listed(VecDeque::new())))
        };
        Box::pin(self.store.read(read))
    }

    fn events(
        &self,
        grant: Grant<ThreadEvents>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<ThreadEvent>>, Refusal>> {
        let threads = self.clone();
        let read = move |tx: &ReadTx<'_>| {
            let place = (grant.read(tx)?.scope(), grant.subject().thread);
            let events = threads.kept().threads.get(&place).cloned();
            let after = after.unwrap_or_default();
            let numbered = (1..).map(Seq).zip(events.unwrap_or_default());
            let events: VecDeque<_> = numbered
                .filter(|(seq, _)| *seq > after)
                .map(|(seq, data)| Event { seq, data })
                .collect();
            Ok(Source::new(Listed(events)))
        };
        Box::pin(self.store.read(read))
    }
}
