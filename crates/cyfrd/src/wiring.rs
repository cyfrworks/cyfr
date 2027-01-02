// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home's parts, each made from those before it. Nothing is made later,
//! and a part that lacks one it needs does not compile.

use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use aqua::seed::Shipped as OfAqua;
use aqua::{Aqua, Unexplained};
use aqua_memory::AquaMemory;
use arca::{Head, Parked, SeenTo, Store, StoreError, WallTime};
use bridge_discord::Discord;
use bridge_slack::Slack;
use bridge_telegram::Telegram;
use bridge_whatsapp::WhatsApp;
use canvas::Canvas;
use compendium::{Compendium, Shipped};
use emissary::{Emissary, Release, ShellBundle, Site, Unsaid};
use opus::ports::{BuildClient, DefinitionTable, ToolTable};
use opus::{EgressPolicy, Loci, LocusClient, LocusEndpoint, LocusPlaces, Opus};
use prima::chat::{Base, ChatBridge};
use prima::identity::grammar::Home as Address;
use prima::task::{Exit, Tasks, Token};
use prima::{Ingress, Reason, Refusal};
use sanctum::{
    Custody, Followed, Foundation, Freshness, Notice, Opened, Ports, Sanctum, Unfollowed, Witness,
};
use tokio::sync::watch;
use tokio::time::{Instant, sleep};

use crate::admin::RELEASE;
use crate::capture::CaptureBridge;
use crate::description::{At, Blobs, Description};
use crate::directory::PinnedDirectory;
use crate::fences::OwnersFences;
use crate::files::PersonsFiles;
use crate::generated::CATALOG_DIGEST;
use crate::generated::roster::catalog;
use crate::listen::{self, Answers, Listeners};
use crate::locus::Dial;
use crate::opening::Stop;
use crate::outward::{Outward, Sockets};
use crate::place::Places;
use crate::roster::{Roster, mailbox};
use crate::scope::{Policy, Scope, work};

/// What a home is made with beside its rows, read before its file is
/// touched: a description that names what is not there opens nothing.
pub(crate) struct Prepared {
    directory: PinnedDirectory,
    freshness: Freshness,
    ways: Opened,
    /// What the release ships, where one is given: entries, and of Aqua.
    seed: Option<(Vec<Shipped>, OfAqua)>,
    locus: Option<LocusEndpoint>,
    /// Where whoever hosts the home gives it places on nodes.
    place: Option<PathBuf>,
    egress: EgressPolicy,
    outward: Arc<Outward>,
    /// One for each chat platform.
    bridges: Vec<Box<dyn ChatBridge>>,
    site: Site,
}

impl Prepared {
    /// Reads what `d` names. Its Locus is taken out of it, with the secret
    /// that is no one else's to hold.
    pub(crate) fn of(d: &mut Description) -> Result<Self, Stop> {
        let wrong = |name: &str, why: &dyn std::fmt::Display| {
            Stop::Refused(format!("the description: {name}: {why}"))
        };
        match &d.blobs {
            None => {}
            Some(Blobs::Folder(at)) if *at == d.folder.join("blobs") => {}
            Some(Blobs::Folder(_) | Blobs::Bucket(_)) => {
                let why = "this release keeps them in the home's folder, in blobs";
                return Err(wrong("blobs", &why));
            }
        }
        listen::apart(d)?;
        let shell = d.prism.as_deref().map(ShellBundle::read).transpose();
        let ships = |at| {
            let entries = Shipped::all(at)?;
            let of_aqua = OfAqua::read(at, &entries)?;
            Ok((entries, of_aqua))
        };
        let seed = d.seed.as_deref().map(ships).transpose();
        // Where a platform is, as the description says or as itself has it.
        let at = |name: &str, said: &Option<String>, own: &str| {
            Base::parse(said.as_deref().unwrap_or(own).to_owned()).map_err(|why| wrong(name, &why))
        };
        let telegram = at("telegram_api", &d.telegram_api, bridge_telegram::API)?;
        let discord = at("discord_api", &d.discord_api, bridge_discord::API)?;
        let gateway = at(
            "discord_gateway",
            &d.discord_gateway,
            bridge_discord::GATEWAY,
        )?;
        let whatsapp = at("whatsapp_api", &d.whatsapp_api, bridge_whatsapp::API)?;
        // Its sockets are dialed at Slack's own names alone.
        let slack = at("slack", &None, bridge_slack::API)?;
        let outward = Arc::new(Outward::new(d.egress.clone())?);
        let hosts = d.listeners.iter().map(|it| (it.ingress, it.hosts.clone()));
        let own_port = d.listeners.iter().find_map(|it| match &it.at {
            At::Address(at) if it.ingress == Ingress::Proxy => Some(at.port()),
            At::Address(_) | At::Socket(_) | At::Given(_) => None,
        });
        Ok(Self {
            directory: PinnedDirectory::new(d.directory.clone(), &d.directory_roots)?,
            freshness: d.freshness,
            ways: std::mem::take(&mut d.ways),
            seed: seed.map_err(|why: Refusal| wrong("seed", &why))?,
            bridges: vec![
                Box::new(Telegram::new(telegram)),
                Box::new(Slack::new(slack)),
                Box::new(Discord::new(discord, gateway)),
                Box::new(WhatsApp::new(whatsapp)),
            ],
            site: Site {
                hosts: hosts.collect(),
                own_port,
                of_a_peer: d.limits.of_a_peer,
                directory: d.directory.as_str().to_owned(),
                shell: shell.map_err(|why| wrong("prism", &why))?,
                link_secret: d.link_secret.take(),
                addresses: outward.clone(),
                dials: Arc::new(Sockets::new(d.egress.clone(), &d.chat_socket_roots)?),
            },
            outward,
            egress: d.egress.clone(),
            place: d.place.take(),
            locus: d.locus.take().map(|its| LocusEndpoint {
                dial: Arc::new(Dial::new(its.address, its.identities)),
                service: its.service,
                root: its.root,
                builds: its.builds,
                backends: its.backends,
            }),
        })
    }
}

/// An open home, and a handle to each part of it. A part has work of its
/// own whether or not an operation of its is ever called, so the roster's
/// handles are no stand-in for these.
pub(crate) struct Home {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    opus: Arc<Opus>,
    canvas: Arc<Canvas>,
    aqua: Arc<Aqua>,
    aqua_memory: Arc<AquaMemory>,
    emissary: Arc<Emissary>,
    scopes: Scopes,
    /// What consumers of the home's records gave up on.
    given_up: watch::Sender<GivenUp>,
    /// How much the domains had begun once each had started what it does by
    /// itself. All they begin after that is work.
    began: OnceLock<u64>,
}

/// Where each kind of work goes on, in the order they are begun. They end in
/// the reverse of it, and so a call is answered for as long as anything may
/// make one.
struct Scopes {
    /// The roster, without which no call by name is answered. It is begun
    /// once.
    roster: Scope,
    /// What the domains do by themselves, and whatever a call began. It is
    /// waited for: a connection that ends ends none of it.
    domains: Scope,
    /// Whatever looks after the home's own files. What is wrong with those
    /// comes right by no second look.
    files: Scope,
    /// The gateway: a chat that cannot be carried ends nothing else.
    chat: Scope,
    /// Whatever answers a connection. What is slow to let go of one takes no
    /// time from what the domains have to settle.
    connections: Scope,
    /// Whoever accepts connections.
    listeners: Scope,
}

impl Scopes {
    fn new(root: &Scope) -> Self {
        // What faults so often in so short a time does not come right by
        // being begun again.
        let policy = Policy::OnFault {
            max: 10,
            within: Duration::from_secs(60),
        };
        Self {
            roster: root.child("roster", Policy::Never),
            domains: root.child("domains", policy),
            files: root.child("files", Policy::Never),
            chat: root.child("chat", Policy::Always),
            connections: root.child("connections", Policy::Never),
            listeners: root.child("listeners", policy),
        }
    }
}

pub(crate) fn home(
    base: Foundation,
    custody: Custody,
    witness: Arc<dyn Witness>,
    prepared: Prepared,
    root: &Scope,
) -> Home {
    let scopes = Scopes::new(root);
    let tasks: Arc<dyn Tasks> = Arc::new(scopes.domains.clone());
    let quota = base.quota();
    let (sending, receiving) = mailbox();
    let chats = prepared.bridges.iter();
    let chats = chats.map(|it| (it.platform(), it.needs())).collect();

    let sanctum = Arc::new(base.open(Ports {
        catalog: catalog(),
        fences: Arc::new(OwnersFences),
        entries: Arc::new(compendium::ports::Facts),
        tools: Arc::new(ToolTable),
        definitions: Arc::new(DefinitionTable {
            egress: prepared.egress.clone(),
            readers: Arc::new(aqua::ports::Readers),
        }),
        handlers: Arc::new(sending),
        directory: Arc::new(prepared.directory),
        freshness: prepared.freshness,
        custody,
        chats,
        ways: prepared.ways,
        witness,
        tasks: tasks.clone(),
    }));
    let locus = Arc::new(LocusClient::new(sanctum.store().home(), prepared.locus));
    let places = prepared.place.map(|at| {
        let places = Places::new(sanctum.store().home(), at);
        Arc::new(places) as Arc<dyn LocusPlaces>
    });
    let loci = Loci::new(sanctum.clone(), locus, places);
    let builds = Arc::new(BuildClient::new(loci.clone()));
    let (shipped, of_aqua) = prepared.seed.unzip();
    let shipped = shipped.unwrap_or_default();
    let compendium = Arc::new(Compendium::new(
        sanctum.clone(),
        builds,
        prepared.outward.clone(),
        quota.clone(),
        shipped,
    ));
    let opus = Arc::new(Opus::new(
        sanctum.clone(),
        compendium.clone(),
        loci,
        prepared.egress,
        prepared.outward,
        quota.clone(),
        Arc::new(aqua::ports::Readers),
    ));
    let canvas = Arc::new(Canvas::new(
        sanctum.clone(),
        Arc::new(PersonsFiles(opus.clone())),
        Arc::new(aqua::ports::Threads),
        quota.clone(),
    ));
    let aqua = Aqua::new(sanctum.clone(), opus.clone(), canvas.clone(), quota);
    let aqua = Arc::new(aqua.shipping(of_aqua));
    let capture = Arc::new(CaptureBridge);
    let aqua_memory = Arc::new(AquaMemory::new(sanctum.clone(), opus.clone(), capture));
    let roster = Roster::new(
        receiving,
        &sanctum,
        &compendium,
        &opus,
        &canvas,
        &aqua,
        &aqua_memory,
    );
    let calls = tasks.clone();
    // It is there before the first part asks another by name.
    scopes.roster.once("calls", |token| {
        Box::pin(async move {
            roster.run(calls, token).await;
            Exit::Done
        })
    });
    let emissary = Arc::new(Emissary::new(
        sanctum.clone(),
        opus.clone(),
        prepared.bridges,
        tasks,
        prepared.site,
        Release {
            catalog: CATALOG_DIGEST,
            version: RELEASE,
        },
    ));
    Home {
        sanctum,
        compendium,
        opus,
        canvas,
        aqua,
        aqua_memory,
        emissary,
        scopes,
        given_up: watch::Sender::default(),
        began: OnceLock::new(),
    }
}

/// How long at the least what answers a connection has to be through once it
/// was told that nobody is there any more.
const LEFT_WITHIN: Duration = Duration::from_secs(1);

/// How often a home that follows a release says how far it is.
const FOLLOWS_EVERY: Duration = Duration::from_secs(2);

/// How often the bytes that nobody holds are looked for.
const COLLECT_EVERY: Duration = Duration::from_secs(10 * 60);

const CORRUPT: Reason = Reason::new("file_corrupt");

/// Deletes the bytes of blobs that nobody holds: at once what the last
/// opening left, and what is let go of since every now and then. A disk that
/// is in its way may not be the next time. A file that no release wrote is a
/// fault, and no home goes on with one.
async fn collects(store: Store, token: Token) -> Exit {
    loop {
        let collected = tokio::select! {
            () = token.cancelled() => return Exit::Done,
            collected = store.collect() => collected,
        };
        match collected {
            Ok(_) => {}
            Err(StoreError::NotOwner) => return Exit::Done,
            Err(StoreError::Corrupt { .. }) => return Exit::Fault(CORRUPT),
            Err(why) => eprintln!("cyfrd: bytes that nobody holds are still there: {why}"),
        }
        tokio::select! {
            () = token.cancelled() => return Exit::Done,
            () = sleep(COLLECT_EVERY) => {}
        }
    }
}

/// Says what whoever looks after the home is to know of it, once as it begins
/// to be so and once as it is over.
async fn notes(mut notices: watch::Receiver<Option<Notice>>, token: Token) -> Exit {
    loop {
        tokio::select! {
            () = token.cancelled() => return Exit::Done,
            changed = notices.changed() => if changed.is_err() {
                return Exit::Done;
            }
        }
        match *notices.borrow_and_update() {
            Some(Notice::Unwitnessed { refused, .. }) => eprintln!(
                "cyfrd: the home's rollback witness {}: what is taken away meanwhile would be \
                 back in a file of before",
                if refused {
                    "refuses this home"
                } else {
                    "does not answer"
                }
            ),
            None => eprintln!("cyfrd: the home's rollback witness has all that was taken away"),
        }
    }
}

/// Says at which addresses a device was asked to sign in here and left, each
/// once: nobody else learns that what stands in front of the home tells it
/// another address than its people come by, since a page opens all the same.
async fn leaves(mut unsigned: watch::Receiver<Vec<Address>>, token: Token) -> Exit {
    let mut said = 0;
    loop {
        let known = unsigned.borrow_and_update().clone();
        for address in known.iter().skip(said) {
            eprintln!(
                "cyfrd: an app was asked to sign in at {} and left without an answer. It signs \
                 only for the address its person gave it. If that is another one, the proxy in \
                 front has to pass on Host and X-Forwarded-Proto as its people's browsers have \
                 them",
                address.as_str()
            );
        }
        said = known.len();
        tokio::select! {
            () = token.cancelled() => return Exit::Done,
            changed = unsigned.changed() => if changed.is_err() {
                return Exit::Done;
            }
        }
    }
}

/// Says what the proxy in front leaves out, for which nobody it brings is
/// answered, each once, and what its operator does about it.
async fn unsaid(mut unsaid: watch::Receiver<BTreeSet<Unsaid>>, token: Token) -> Exit {
    let mut said = BTreeSet::new();
    loop {
        let known = unsaid.borrow_and_update().clone();
        for lacks in known.difference(&said) {
            let what = match lacks {
                Unsaid::Host => {
                    "writes where it goes to as the Host, and not the one that a browser asked \
                     for: nginx needs `proxy_set_header Host $http_host`"
                }
                Unsaid::Scheme => {
                    "does not say once in X-Forwarded-Proto whether a browser came by http or https"
                }
            };
            eprintln!(
                "cyfrd: a proxy brought a request and {what}. Nothing that comes so is answered. \
                 CYFR's README has the lines for the proxy, under \"Your own proxy\""
            );
        }
        said = known;
        tokio::select! {
            () = token.cancelled() => return Exit::Done,
            changed = unsaid.changed() => if changed.is_err() {
                return Exit::Done;
            }
        }
    }
}

/// A line for each reason that `now` counts twice as many turns by as were told
/// of before, which `said` keeps: the first at once, and however many there are,
/// few lines.
pub(crate) fn unexplained(now: &Unexplained, said: &mut Unexplained) -> Vec<String> {
    let mut lines = Vec::new();
    for (why, &count) in now {
        let before = said.entry(why.clone()).or_default();
        if count > *before && count >= *before * 2 {
            *before = count;
            let times = if count == 1 { "once" } else { "times" };
            let many = if count == 1 {
                String::new()
            } else {
                format!("{count} ")
            };
            lines.push(format!(
                "an Aqua could not answer, for a reason that its person is not told: {why} \
                 ({many}{times} since the home opened)"
            ));
        }
    }
    lines
}

/// Says why an Aqua could not answer where whoever asked is told only that
/// nothing runs here or that something went wrong.
async fn explains(mut told: watch::Receiver<Unexplained>, token: Token) -> Exit {
    let mut said = Unexplained::new();
    loop {
        let now = told.borrow_and_update().clone();
        for line in unexplained(&now, &mut said) {
            eprintln!("cyfrd: {line}");
        }
        tokio::select! {
            () = token.cancelled() => return Exit::Done,
            changed = told.changed() => if changed.is_err() {
                return Exit::Done;
            }
        }
    }
}

/// What consumers of the home's records gave up on and nobody has seen to yet,
/// and the last that was done about any.
#[derive(Debug, Default)]
pub(crate) struct GivenUp {
    pub(crate) parked: Vec<Parked>,
    pub(crate) seen_to: Vec<SeenTo>,
}

/// How much is told of what was done about them.
const SEEN_TO: u32 = 20;

/// How long after the home's file could not be read it is read again.
const READ_AGAIN: Duration = Duration::from_secs(1);

impl GivenUp {
    async fn of(store: &Store) -> Result<Self, StoreError> {
        Ok(Self {
            parked: store.parked().await?,
            seen_to: store.seen_to(SEEN_TO).await?,
        })
    }

    /// A line for each consumer that gave up on any that `before` does not
    /// have. It names no record and nobody: the command `dumps` lists them.
    pub(crate) fn since(&self, before: &Self, dumps: Option<&str>) -> Vec<String> {
        let named = |it: &Parked| (it.consumer.clone(), it.seq.0, it.at.0);
        let had: BTreeSet<_> = before.parked.iter().map(named).collect();
        let mut new = BTreeMap::<&str, Vec<&Parked>>::new();
        for parked in self.parked.iter().filter(|it| !had.contains(&named(it))) {
            new.entry(&parked.consumer).or_default().push(parked);
        }
        let lines = new.into_iter().filter_map(|(consumer, new)| {
            let (first, last) = (new.first()?, new.last()?);
            let records = match new.len() {
                1 => "a record".to_owned(),
                many => format!("{many} records"),
            };
            let or_not = if new.iter().all(|it| it.erases) {
                ""
            } else {
                " or let go of"
            };
            let lists = dumps.map(|dumps| {
                format!(" `{dumps}` lists what was given up on, to be tried again{or_not}")
            });
            Some(format!(
                "{consumer} gave up on {records} at {}, for {}. {}{}",
                opus::utc(first.at.0),
                last.reason
                    .as_deref()
                    .unwrap_or("a reason nobody wrote down"),
                last.undone,
                lists.unwrap_or_default(),
            ))
        });
        lines.collect()
    }
}

/// What is said of the records that were let go of as the home opened, since no
/// consumer of this release hears them.
fn unheard(gone: BTreeMap<String, u64>) -> Vec<String> {
    let lines = gone.into_iter().map(|(consumer, records)| {
        let (records, any) = match records {
            1 => ("a record".to_owned(), "it"),
            many => (format!("{many} records"), "them"),
        };
        format!(
            "this release lets go of {records} that {consumer} gave up on: nothing takes {any} \
             any more"
        )
    });
    lines.collect()
}

/// Lets go of what no consumer of this release hears, and says so. Then it says
/// once of each record that a consumer gives up on that it did, of those from
/// before the home opened too, and has whoever asks told what there is.
async fn tells(
    (store, told, dumps): (Store, watch::Sender<GivenUp>, Option<String>),
    token: Token,
) -> Exit {
    loop {
        let gone = tokio::select! {
            () = token.cancelled() => return Exit::Done,
            gone = store.dismiss_unheard() => gone,
        };
        match gone {
            Ok(gone) => {
                for line in unheard(gone) {
                    eprintln!("cyfrd: {line}");
                }
                break;
            }
            Err(StoreError::NotOwner) => return Exit::Done,
            Err(_) => tokio::select! {
                () = token.cancelled() => return Exit::Done,
                () = sleep(READ_AGAIN) => {}
            },
        }
    }
    let mut rises = store.signal(Head::PARKED);
    loop {
        rises.mark_unchanged();
        let read = tokio::select! {
            () = token.cancelled() => return Exit::Done,
            read = GivenUp::of(&store) => read,
        };
        let is_read = match read {
            Ok(now) => {
                for line in now.since(&told.borrow(), dumps.as_deref()) {
                    eprintln!("cyfrd: {line}");
                }
                told.send_replace(now);
                true
            }
            Err(StoreError::NotOwner) => return Exit::Done,
            Err(_) => false,
        };
        tokio::select! {
            () = token.cancelled() => return Exit::Done,
            risen = rises.changed(), if is_read => if risen.is_err() {
                return Exit::Done;
            },
            () = sleep(READ_AGAIN), if !is_read => {}
        }
    }
}

/// Carries what the chats say, and what is said to them.
async fn carries(emissary: Arc<Emissary>, token: Token) -> Exit {
    tokio::select! {
        () = emissary.run_chat() => {}
        // The home closes without having drained it: what it carries ends
        // here.
        () = token.cancelled() => emissary.drain(std::time::Instant::now()).await,
    }
    Exit::Done
}

/// What whoever started the home is told of a part of its release that waits
/// for the next start anywhere, as it does while there is no room. None of one
/// that everybody has.
fn is_short((what, followed): (&str, Followed)) -> Option<String> {
    let told = || format!("this release's {what} are {followed}: the next start tries again");
    followed.is_short().then(told)
}

impl Home {
    /// Settles what the last opening left undone, each part after those it
    /// asks. Nobody is let in before it ends.
    pub(crate) async fn settle(&self) -> Result<(), Refusal> {
        self.sanctum.settle().await?;
        self.compendium.settle().await?;
        self.opus.settle().await?;
        self.aqua.settle().await
    }

    /// Has every athanor follow the release the home opens with. Nobody is let
    /// in before it ends, so it says now and then how far it is, and in the end
    /// how many it had no room for: whoever started the home reads why it
    /// waits, and nothing of whose it is.
    pub(crate) async fn follow(&self) -> Result<(), Unfollowed> {
        let owed = self.compendium.seed().owes().await?;
        let brings = async {
            let entries = self.compendium.seed().brings(&owed).await?;
            Ok::<_, Unfollowed>((entries, self.aqua.brings(&owed).await?))
        };
        tokio::pin!(brings);
        let (entries, aqua) = loop {
            tokio::select! {
                brought = &mut brings => break brought?,
                () = sleep(FOLLOWS_EVERY) => eprintln!("cyfrd: {}", owed.progress()),
            }
        };
        for short in [("entries", entries), ("Aqua", aqua)] {
            if let Some(told) = is_short(short) {
                eprintln!("cyfrd: {told}");
            }
        }
        Ok(())
    }

    /// Starts what each part does by itself, in the same order. `dumps` is the
    /// command that whoever looks after the home is told of.
    pub(crate) fn start(&self, dumps: Option<String>) {
        self.sanctum.start();
        self.compendium.start();
        self.opus.start();
        self.canvas.start();
        self.aqua.start();
        self.aqua_memory.start();
        self.began.get_or_init(|| self.scopes.domains.begun());
        let store = self.sanctum.store().clone();
        self.scopes.files.run("blobs", work(store, collects));
        let notices = self.sanctum.notices();
        self.scopes.files.run("notices", work(notices, notes));
        let unexplained = self.aqua.unexplained();
        self.scopes
            .files
            .run("unexplained", work(unexplained, explains));
        let unsigned = self.emissary.unsigned();
        self.scopes.files.run("unsigned", work(unsigned, leaves));
        let left_out = self.emissary.unsaid();
        self.scopes.files.run("unsaid", work(left_out, unsaid));
        let given_up = (self.sanctum.store().clone(), self.given_up.clone(), dumps);
        self.scopes.files.run("given-up", work(given_up, tells));
        let emissary = self.emissary.clone();
        self.scopes.chat.run("gateway", work(emissary, carries));
    }

    /// Lets people in by `listeners`.
    pub(crate) fn lets_in(&self, listeners: Listeners) {
        let emissary = self.emissary.clone();
        let answers: Answers = Arc::new(move |sealed| {
            let emissary = emissary.clone();
            Box::pin(async move { emissary.serve(sealed).await })
        });
        let scopes = (&self.scopes.listeners, &self.scopes.connections);
        listeners.serve(scopes, &answers);
    }

    /// Takes nothing new, and lets what was asked be answered by `deadline`.
    /// It says what was not. The home is on its Locus all the while: a run
    /// that somebody waits for may still ask it for something.
    pub(crate) async fn drains(&self, deadline: Instant) -> Vec<String> {
        self.scopes.listeners.close(deadline).await;
        self.emissary.drain(deadline.into_std()).await;
        let deadline = deadline.max(Instant::now() + LEFT_WITHIN);
        self.scopes.connections.close(deadline).await
    }

    /// The connections and sockets that are open and the chats that are
    /// carried, and each time that changes.
    pub(crate) fn open(&self) -> watch::Receiver<usize> {
        self.emissary.open_connections()
    }

    /// What whoever looks after the home is to know of it.
    pub(crate) fn notices(&self) -> watch::Receiver<Option<Notice>> {
        self.sanctum.notices()
    }

    /// What consumers gave up on, for whoever looks after the home to see to.
    pub(crate) fn given_up(&self) -> watch::Receiver<GivenUp> {
        self.given_up.subscribe()
    }

    /// Who may reach the home through the link, and what link that is.
    pub(crate) fn link(&self) -> sanctum::Link {
        self.sanctum.link()
    }

    /// Whether nothing goes on by what this process has in hand: no connection
    /// is open and no chat carried, nothing that a call, a runner or a time
    /// began is at work, and no turn or build is.
    fn is_quiet(&self) -> bool {
        let began = self.began.get().copied().unwrap_or(0);
        *self.open().borrow() == 0
            && !self.scopes.connections.is_at_work(0)
            && !self.scopes.domains.is_at_work(began)
    }

    /// Whether the home rests: nothing goes on, by its rows either, no copy of
    /// it is being made, and no consumer is owed anything. What cannot be told
    /// is not taken for rest.
    pub(crate) async fn rests(&self) -> bool {
        let upkeep = self.sanctum.store().upkeep();
        upkeep.is_none_or(|upkeep| !upkeep.goes_on)
            && self.is_quiet()
            && self.sanctum.store().is_behind().await == Ok(false)
            && self.opus.is_busy().await == Ok(false)
            && self.is_quiet()
    }

    /// When the home next has something to do though nobody asks it: at once
    /// where a consumer is behind, or nothing can be told. None where nothing
    /// is due at any time.
    pub(crate) async fn next_wake(&self) -> Option<WallTime> {
        let store = self.sanctum.store();
        if store.is_behind().await != Ok(false) {
            return Some(store.now());
        }
        let runs = self.opus.next_wake().await.unwrap_or(Some(store.now()));
        let cards = self.sanctum.next_wake().await.unwrap_or(Some(store.now()));
        let upkeep = store.upkeep().map(|upkeep| upkeep.due);
        runs.into_iter().chain(cards).chain(upkeep).min()
    }
}

#[cfg(test)]
#[path = "../tests/unit/wiring.rs"]
pub(crate) mod tests;
