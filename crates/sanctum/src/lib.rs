// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! May this caller do this, here, now? Sanctum answers it for the whole
//! home, and keeps what the answer stands on.
//!
//! Every operation and stream passes the `Gate`. What comes out, `Admitted`
//! or `Grant`, is the only thing a domain's handler takes, and it opens a
//! person's rows only after reading again, in the handler's own
//! transaction, that the right still stands.
#![forbid(unsafe_code)]
// The table of statements is read one statement to a level.
#![recursion_limit = "1024"]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("sanctum's `testkit` feature is for tests: a release build must not enable it");

// Generated code names this crate as every other crate does.
extern crate self as sanctum;

pub mod asking;
pub mod authority;
mod called;
pub mod cards;
mod channels;
mod consumers;
mod custody;
mod deck;
mod devices;
mod door;
mod entropy;
mod events;
mod flow;
mod follow;
mod gate;
mod grants;
mod handlers;
mod instead;
mod letting;
mod link;
mod live;
mod names;
#[expect(
    clippy::large_enum_variant,
    reason = "an answer is made once and written out, and never kept in number"
)]
#[path = "gen.rs"]
pub mod ops;
pub mod outward;
mod overdue;
mod people;
mod ports;
mod projection;
mod purge;
mod rates;
mod reactions;
mod readings;
mod restore;
mod room;
mod rows;
mod settings;
mod shared_threads;
mod shares;
mod source;
mod standings;
mod tables;
mod taken;
mod tally;
#[cfg(feature = "testkit")]
pub mod testing;
mod vault;
#[cfg(test)]
#[path = "../tests/vectors/mod.rs"]
mod vectors;
mod ways;
mod whose;
mod witness;
pub mod writes;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use arca::{
    AthanorGrant, AthanorRead, Consumer, SeatCheck, SecurityCap, Store, Tx, WallTime, WriteTx,
};
use prima::digest::Digest;
use prima::secret::Secret;
use prima::task::{BoxFuture, Exit, Tasks, Token};
use prima::{EntryRef, PersonId, Refusal, RestoreId, Revision, Seq, SharedThreadId, StandingId};
use tokio::sync::watch;

pub use called::usual;
pub use channels::{CHANNELS, Channel, Channels, Paired, Posted, Writer, Written};
pub use consumers::{
    ENTRY_ACTIVATED, EntryActivated, PROGRAM_SESSION_ENDED, ProgramSessionEnded, ProgramVersion,
    RUN_ENDED, RunEnded, TURN_ENDED, TurnEnded,
};
pub use custody::{
    ANSWER_TOO_LARGE, ANSWER_UNMASKABLE, Attach, Attached, Custody, Disclosed, Floor, GrantCode,
    GrantStep, MacScheme, Masked, PresentedMac, Raw, Reader, Recipient, Relayed, Upgrade, Verified,
};
pub use deck::{
    CARD_SETTLED, CardAnswer, CardSettled, DENIED_BY_PERSON, TURN_USE_MS, UNANSWERED, WAITS_MS,
};
pub use devices::{
    ANSWERS_WITHIN, Asking, Connection, DEVICES, Devices, Greeted, LetIn, Proving, Settled, Stands,
    Waits,
};
pub use events::{
    ATHANOR_FOLLOW, ATHANOR_PURGING, AUTHORITY_REDUCED, PERSON_RESUMED, SEAT_CHANGED,
    SHARED_THREAD_PURGING, STANDING_CHANGED, SeatChanged, StandingChange, StandingChanged,
};
pub use flow::{Clearance, Cleared, Flow, Said};
pub use follow::{Bringing, Followed, Following, Unfollowed};
pub use gate::{
    Admitted, Answered, CallKey, Caller, CameBy, Ends, Execution, Gate, GoOn, Grant,
    IDEMPOTENCY_RETENTION_MS, Outcome, PersonCaller, RawCall, RawSubject, Repeat, RunClaim,
    Session, StandingCaller, Subscription, TurnClaim, unrepeatable,
};
pub use grants::{Addresses, CameBack};
pub use link::{Channel as LinkChannel, Knock, LINK_REFUSED, Link, Moved, Reach, Tracked};
pub use outward::{OutwardHttp, Unattached, Unheard};
pub use people::{
    ATHANOR_MADE, AthanorMade, Challenge, Freshness, NewSession, People, SessionToken,
    SignInAnswer, is_paused,
};
pub use ports::{
    ACCOUNT_UNKNOWN, BegunBy, Chats, Credentials, Definitions, DirectoryTransport, Dispatch,
    EntryFacts, ExecutionFences, Handlers, Logged, Naming, OfTheCrew, Place, Ports, Subscribe,
    ToolFacts, ToolProxy,
};
pub use prima::GateRejection;
pub use prima::flow::Widening;
pub use projection::{Picture, Telling, projects};
pub use rates::{Allowance, Amount, Client, retry_after_s};
pub use reactions::{Entered, Left, Reactions};
pub use shared_threads::{SHARED_THREADS, Seated, SharedThreads, Unseated};
pub use shares::SHARE_USED_UP;
pub use source::{Event, Items, Source};
pub use standings::{StandingLive, Standings};
pub use vault::{VAULT, Vault, VaultEntry};
pub use ways::{Opened, Ways};
pub use whose::Whose;
pub use witness::{Notice, Witness};

/// Sanctum's tables, the records its commits owe and its own consumer of
/// them, for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::SanctumTables>()
    .emitting(&[
        ATHANOR_MADE,
        ATHANOR_FOLLOW,
        CARD_SETTLED,
        ATHANOR_PURGING,
        SHARED_THREAD_PURGING,
        STANDING_CHANGED,
        SEAT_CHANGED,
        PERSON_RESUMED,
        AUTHORITY_REDUCED,
    ])
    .consuming(&[
        <purge::Purge as arca::Consumer>::SPEC,
        <consumers::EntryChanges as arca::Consumer>::SPEC,
        <consumers::EndedWork as arca::Consumer>::SPEC,
        <witness::Reductions as arca::Consumer>::SPEC,
    ]);

/// What every part of Sanctum reads and mints with.
struct Core {
    store: Store,
    cap: Arc<SecurityCap>,
    /// Every operation and stream of the home, with what each is called.
    catalog: Arc<prima::Catalog>,
    judge: Box<dyn gate::Judge>,
    fences: Arc<dyn ExecutionFences>,
    entries: Arc<dyn EntryFacts>,
    tools: Arc<dyn ToolProxy>,
    definitions: Arc<dyn Definitions>,
    directory: Arc<dyn DirectoryTransport>,
    freshness: Freshness,
    /// The readings of accounts that are under way.
    readings: Arc<readings::Readings>,
    /// Whose name is asked for, and when the registry was last asked.
    asking: names::Asking,
    custody: Custody,
    chats: ports::Chats,
    /// The accounts whose tokens are being changed now.
    renewals: grants::Renewals,
    at_work: gate::AtWork,
    /// How often anyone did anything this minute.
    counts: rates::Counts,
    /// What of this hour's calls is counted and not written down.
    tallies: tally::Tallies,
    /// How many calls and subscriptions of nobody were refused.
    nobodys: AtomicU64,
    /// The sign-ins that wait for their answer.
    waiting: people::Waiting,
    /// What ends with each session, and with each right to read.
    sessions: Arc<people::Sessions>,
    rights: Arc<live::Rights>,
    /// The devices that are connected, what of an unlock waits, and what
    /// the devices' certificates are signed with.
    connections: Arc<devices::Connections>,
    unlocking: Arc<devices::Unlocking>,
    /// What the devices that wait asked for.
    letting: letting::Letting,
    installation: devices::Installation,
    /// What this opening shows devices that it is the home's by.
    answering: whose::Answering,
    /// What this opening knows of the link: its control channels, the
    /// sockets peers hold and who is joining.
    link: Arc<link::Roster>,
    /// How the home is reached.
    ways: ways::Known,
    witnessing: witness::Witnessing,
}

impl Core {
    /// Sanctum's rows as `tx` sees them.
    fn rows<'t, 'x: 't>(&'t self, tx: &'t impl Tx<'x>) -> tables::Rows<'t, 'x> {
        tables::Rows::of(tx.read_security(&self.cap))
    }

    /// The same rows, to write in the writer's transaction.
    fn rows_mut<'t, 'x: 't>(&'t self, tx: &'t WriteTx<'x>) -> tables::RowsMut<'t, 'x> {
        tables::RowsMut::of(tx.security(&self.cap))
    }
}

/// The first stage: the store and the capability, and no port. A declared
/// restore runs here, before anything exists that it could take from.
pub struct Foundation {
    store: Store,
    cap: Arc<SecurityCap>,
}

/// What a restore did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Restored {
    /// How many people have something to look over.
    pub checklists: u32,
}

/// A restore that did not commit. Nothing changed, and the next opening
/// tries again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RestoreError {
    /// The disk has no room for it: this much is needed.
    Full {
        needs_bytes: u64,
    },
    Failed(arca::StoreError),
}

impl Foundation {
    pub fn new(store: Store, cap: SecurityCap) -> Self {
        Self {
            store,
            cap: Arc::new(cap),
        }
    }

    /// How much each person may store.
    pub fn quota(&self) -> Arc<dyn arca::Quota> {
        Arc::new(people::StorageQuota {
            cap: self.cap.clone(),
        })
    }

    /// Gives the home a setup token in the place of any it had, and answers
    /// it, once: whoever opens it first administers the home.
    pub async fn mint_setup_token(&self) -> Result<Secret<String>, Refusal> {
        people::mint_setup(&self.store, &self.cap).await
    }

    /// Takes away, in one transaction, every authority that acts by itself.
    pub async fn restore(&self, id: RestoreId) -> Result<Restored, RestoreError> {
        restore::restore(self, id).await
    }

    /// The second stage. It takes the foundation whole, so the capability
    /// has had one holder throughout.
    pub fn open(self, ports: Ports) -> Sanctum {
        Sanctum::assemble(self, Box::new(live::Live), ports)
    }
}

/// Every part of Sanctum, once it has its ports.
pub struct Sanctum {
    core: Arc<Core>,
    gate: Gate,
    tasks: Arc<dyn Tasks>,
}

impl Sanctum {
    fn assemble(base: Foundation, judge: Box<dyn gate::Judge>, ports: Ports) -> Self {
        // What the teller is asked of is what the home's rows keep.
        let (store, cap) = (base.store.clone(), base.cap.clone());
        ports
            .custody
            .keeps(Arc::new(grants::KeptRows { store, cap }));
        let core = Arc::new(Core {
            sessions: Arc::new(people::Sessions::new(base.store.clone())),
            store: base.store,
            cap: base.cap,
            catalog: Arc::new(ports.catalog),
            judge,
            fences: ports.fences,
            entries: ports.entries,
            tools: ports.tools,
            definitions: ports.definitions,
            directory: ports.directory,
            freshness: ports.freshness,
            readings: Arc::default(),
            asking: names::Asking::default(),
            custody: ports.custody,
            chats: ports.chats,
            renewals: grants::Renewals::default(),
            at_work: gate::AtWork::default(),
            counts: rates::Counts::default(),
            tallies: tally::Tallies::default(),
            nobodys: AtomicU64::new(0),
            waiting: people::Waiting::default(),
            rights: Arc::default(),
            connections: Arc::default(),
            unlocking: Arc::default(),
            letting: letting::Letting::default(),
            installation: devices::Installation::default(),
            answering: whose::Answering::default(),
            link: Arc::default(),
            ways: ways::Known::of(ports.ways),
            witnessing: witness::Witnessing::by(ports.witness),
        });
        let gate = Gate::new(core.clone(), ports.handlers);
        Self {
            core,
            gate,
            tasks: ports.tasks,
        }
    }

    /// The handle every domain keeps its own rows through.
    pub fn store(&self) -> &Store {
        &self.core.store
    }

    pub fn gate(&self) -> &Gate {
        &self.gate
    }

    /// What whoever looks after the home is to know of it, for as long as it is
    /// so, and each time that changes. None while there is nothing.
    pub fn notices(&self) -> watch::Receiver<Option<Notice>> {
        self.core.witnessing.notices()
    }

    /// How many calls and subscriptions of nobody the Gate has refused since
    /// the home opened. It writes none of them down.
    pub fn refused_of_nobody(&self) -> u64 {
        self.core.nobodys.load(Ordering::Relaxed)
    }

    pub fn cards(&self) -> cards::Cards {
        cards::Cards::new(self.core.clone())
    }

    pub fn channels(&self) -> Channels {
        Channels::new(self.core.clone())
    }

    /// The teller's one client.
    pub fn custody(&self) -> &Custody {
        &self.core.custody
    }

    /// A person's devices, for whoever has their channels.
    pub fn devices(&self) -> Devices {
        Devices::new(self.core.clone())
    }

    /// Counts one delivery from `client` to a webhook, or to a chat whose
    /// platform posts what is written, or refuses it past what one posts in
    /// a minute: before anything of it is read or kept, whichever it names
    /// and whether there is one.
    pub fn delivered_from(&self, client: Client) -> Result<(), Refusal> {
        let tried = rates::Tried::from(client, rates::Kind::Delivery);
        self.core.count(&[tried])
    }

    pub fn flow(&self) -> Flow {
        Flow::new(self.core.clone())
    }

    /// Gives the home a setup token in the place of any it had, and answers
    /// it, once (`Foundation::mint_setup_token`).
    #[cfg(any(test, feature = "testkit"))]
    pub async fn mint_setup_token(&self) -> Result<Secret<String>, Refusal> {
        people::mint_setup(&self.core.store, &self.core.cap).await
    }

    /// Who may reach the home through the link.
    pub fn link(&self) -> Link {
        Link::new(self.core.clone())
    }

    pub fn people(&self) -> People {
        People::new(self.core.clone())
    }

    pub fn reactions(&self) -> Reactions {
        Reactions::new(self.core.clone())
    }

    pub fn shared_threads(&self) -> SharedThreads {
        SharedThreads::new(self.core.clone())
    }

    /// Of the version of `entry` that its person uses: the digest of its
    /// manifest, or none where they use none.
    pub fn in_use(
        &self,
        rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<Digest>, Refusal> {
        let code = self.core.entries.in_use(rows, entry)?;
        Ok(code.map(|code| code.manifest))
    }

    pub fn standings(&self) -> Standings {
        Standings::new(self.core.clone())
    }

    pub fn vault(&self) -> Vault {
        Vault::new(self.core.clone())
    }

    /// How the home is reached.
    pub fn ways(&self) -> Ways {
        Ways::new(self.core.clone())
    }

    /// How the home shows a device which one it is.
    pub fn home_proof(&self) -> Whose {
        Whose::new(self.core.clone())
    }

    /// `person`'s own athanor, for an attempt of a run or a step of a turn
    /// that goes on after whoever started it has gone: a browser that
    /// signed out ends none of what it began. Nothing of a session is asked.
    /// In `tx` the person and their athanor are live, the standing the work
    /// was started by still acts, if it was started by one, and the owner
    /// of `claim` holds it open at that very fence in that person's own
    /// rows. An attempt or a step that ended, was taken over, or is anyone
    /// else's opens nothing.
    pub fn enter_execution<'x>(
        &self,
        tx: &impl Tx<'x>,
        person: PersonId,
        claim: Execution,
        standing: Option<StandingId>,
    ) -> Result<AthanorGrant<'x>, Refusal> {
        let basis = self.core.continuing(tx, person, claim, standing)?;
        self.core.enter(tx, &basis)
    }

    /// The same person's seat in an open shared thread, for the same work
    /// and on the same grounds, if they sit there in `tx`.
    pub fn seat_execution<'x>(
        &self,
        tx: &impl Tx<'x>,
        person: PersonId,
        claim: Execution,
        standing: Option<StandingId>,
        thread: SharedThreadId,
    ) -> Result<SeatCheck<'x>, Refusal> {
        let basis = self.core.continuing(tx, person, claim, standing)?;
        self.core.seat(tx, &basis, thread)
    }

    /// Whether work of `person`'s may begin or go on as `tx` has them: also
    /// what was asked for by a standing, at the revision it acted by then
    /// (`Standings::acting`). One that was suspended since may not, though it
    /// was given back. What asked for it has the place `record` among the
    /// home's (`arca::Delivered::seq`): what an account was closed after is
    /// over for good.
    pub fn may_go_on(
        &self,
        tx: &WriteTx<'_>,
        person: PersonId,
        standing: Option<(StandingId, Revision)>,
        record: Seq,
    ) -> Result<GoOn, Refusal> {
        let (core, rows) = (&self.core, self.core.rows(tx));
        if let Some((id, by)) = standing
            && core.judge.acting(&rows, id)? != Some(by)
        {
            return Ok(GoOn::Never);
        }
        let standing = standing.map(|(id, _)| id);
        core.judge.may_go_on(&rows, person, standing, record)
    }

    /// `person`'s own athanor, for whoever ends the work `claim` or asks
    /// whether it may go on, while it is open: also where what started it acts
    /// no more, and while their account cannot be read.
    pub fn looks_after<'x>(
        &self,
        tx: &WriteTx<'x>,
        person: PersonId,
        claim: Execution,
    ) -> Result<AthanorGrant<'x>, Refusal> {
        self.core.looks_after(tx, person, claim)
    }

    /// What is cancelled once an attempt or a step of `person`'s that
    /// `standing` started, or they themselves, may go on no more: the home
    /// lets them in no more, their athanor is archived, or that standing no
    /// longer acts. A browser that signs out cancels nothing.
    ///
    /// Whoever waits on such work takes this before `enter_execution` or
    /// `seat_execution`. A right that ended by then is refused there, and one
    /// that ends later cancels this.
    pub fn watch_execution(&self, person: PersonId, standing: Option<StandingId>) -> Token {
        self.core.judge.watch(&self.core, person, standing, None)
    }

    /// What starts work a caller does not wait for.
    pub fn tasks(&self) -> &Arc<dyn Tasks> {
        &self.tasks
    }

    /// Settles what the last opening left undone. It runs before the Gate
    /// opens. A call that opening admitted and never ended is left as it
    /// is: its row has no ending, and whoever makes it again is told that
    /// what became of it is not known.
    ///
    /// A home whose teller does not say by which key it is known opens to
    /// nobody: no device of anyone's would say a word to it.
    ///
    /// Whoever signed in at an address that the home has no more is signed out.
    pub fn settle(&self) -> BoxFuture<'_, Result<(), Refusal>> {
        Box::pin(async {
            let home_key = self.core.vouched().await?.home_key;
            self.core.leaves_addresses(home_key).await?;
            self.ways().told().await?;
            Ok(())
        })
    }

    /// Owes every live athanor the record that has it follow the release this
    /// home opens with, once in an opening and before anyone is let in.
    pub async fn owes_follow(&self) -> Result<Following, Unfollowed> {
        follow::owes(&self.core).await
    }

    /// Starts Sanctum's own consumers of the records they are owed. What
    /// nobody reads any more is looked for, and so is what the directory says
    /// of the accounts that are here and what its registry calls each. A
    /// card ends at its time by itself; a code and a session each end at theirs
    /// when they are next looked at.
    pub fn start(&self) {
        self.consumes(purge::Purge {
            core: self.core.clone(),
        });
        self.consumes(consumers::EntryChanges::of(self));
        self.consumes(consumers::EndedWork::of(self));
        let reductions = Arc::new(witness::Reductions(self.core.clone()));
        let tells =
            move |token| -> BoxFuture<'static, Exit> { Box::pin(reductions.clone().run(token)) };
        let name = <witness::Reductions as Consumer>::SPEC.name;
        self.tasks.run(name, Box::new(tells));
        let core = self.core.clone();
        let sweeps = move |token| -> BoxFuture<'static, Exit> {
            Box::pin(purge::sweeps(core.clone(), token))
        };
        self.tasks.run("sanctum.retention", Box::new(sweeps));
        let core = self.core.clone();
        let cards = move |token| -> BoxFuture<'static, Exit> {
            Box::pin(overdue::watches(core.clone(), token))
        };
        self.tasks.run("sanctum.cards", Box::new(cards));
        let core = self.core.clone();
        let follows = move |token| -> BoxFuture<'static, Exit> {
            Box::pin(people::follows(core.clone(), token))
        };
        self.tasks.run("sanctum.directory", Box::new(follows));
        let core = self.core.clone();
        let names = move |token| -> BoxFuture<'static, Exit> {
            Box::pin(names::follows(core.clone(), token))
        };
        self.tasks.run("sanctum.names", Box::new(names));
    }

    /// When Sanctum next has something to do though nobody asks it, which may
    /// have passed: the first open card ends then. None where none is open.
    pub async fn next_wake(&self) -> Result<Option<WallTime>, Refusal> {
        overdue::next(&self.core).await
    }

    /// Hands `consumer` the records it is owed for as long as the home is
    /// open. Each domain starts its own so.
    pub fn consumes<C: Consumer>(&self, consumer: C) {
        let (store, consumer) = (self.core.store.clone(), Arc::new(consumer));
        let work = move |token| -> BoxFuture<'static, Exit> {
            let (store, consumer) = (store.clone(), consumer.clone());
            Box::pin(async move {
                store.consume(consumer, token).await;
                Exit::Done
            })
        };
        self.tasks.run(C::SPEC.name, Box::new(work));
    }
}
