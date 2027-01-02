// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home whose people's programs run on the nodes of a hosting group. What each
//! athanor keeps is on one node, and it is found there again or nowhere.

use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use arca::testkit::read_by_hand;
use opus::ports::{NoPlace, Placed, Room};
use opus::testkit::locus::backends::{Code, Operation};
use opus::testkit::locus::homes::{Homes, home as usual};
use opus::testkit::programs::brain::FakeBrain;

use tokio::sync::Notify;

use super::*;
use crate::support::{Folder, stops};

const ONE: &str = "00000000000000000000000000000001";
const OTHER: &str = "00000000000000000000000000000002";

/// What whoever hosts the home was asked, in order.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Asked {
    Place {
        handle: String,
        node: Option<String>,
    },
    Release {
        handle: String,
        node: String,
        last: bool,
    },
}

/// A hosting group: each node's Locus, and what is said of it. A place that no
/// node is named for is on the first that has room.
#[derive(Clone)]
struct Group(Arc<Mutex<State>>);

struct State {
    nodes: BTreeMap<String, (Homes, FakeBackends)>,
    /// Those that have no room, and those that are not to be had.
    full: BTreeSet<String>,
    gone: BTreeSet<String>,
    asked: Vec<Asked>,
    known: BTreeSet<String>,
    /// Whether a place that was asked for is answered once a test says so, or
    /// is not though it is had.
    waits: Option<Arc<Notify>>,
    is_unheard: bool,
}

impl Group {
    async fn new() -> Self {
        let mut nodes = BTreeMap::new();
        for (secret, node) in [(1, ONE), (2, OTHER)] {
            let homes = Homes::of([(usual(), [secret; 32])]);
            let backends = FakeBackends::serving(homes.clone()).await;
            backends.gives_vms();
            backends.plays("the-shell", || echoes);
            nodes.insert(node.to_owned(), (homes, backends));
        }
        Self(Arc::new(Mutex::new(State {
            nodes,
            full: BTreeSet::new(),
            gone: BTreeSet::new(),
            asked: Vec::new(),
            known: BTreeSet::new(),
            waits: None,
            is_unheard: false,
        })))
    }

    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.0.lock().unwrap()
    }

    fn at(&self, node: &str) -> FakeBackends {
        self.state().nodes[node].1.of(usual())
    }

    fn asked(&self) -> Vec<Asked> {
        self.state().asked.clone()
    }

    /// The nodes that were named as a place was asked for, in order.
    fn named(&self) -> Vec<Option<String>> {
        let asked = self.asked().into_iter();
        let named = asked.filter_map(|asked| match asked {
            Asked::Place { node, .. } => Some(node),
            Asked::Release { .. } => None,
        });
        named.collect()
    }

    fn released(&self) -> Vec<(String, bool)> {
        let asked = self.asked().into_iter();
        let released = asked.filter_map(|asked| match asked {
            Asked::Release { node, last, .. } => Some((node, last)),
            Asked::Place { .. } => None,
        });
        released.collect()
    }

    fn is_full(&self, node: &str, is: bool) {
        let mut state = self.state();
        if is {
            state.full.insert(node.to_owned());
        } else {
            state.full.remove(node);
        }
    }

    fn is_gone(&self, node: &str, is: bool) {
        let mut state = self.state();
        state.nodes[node].1.is_down(is);
        if is {
            state.gone.insert(node.to_owned());
        } else {
            state.gone.remove(node);
        }
    }

    /// A home with no Locus of its own that this hosts.
    fn home(&self) -> Home {
        self.with(None)
    }

    fn with(&self, own: Option<LocusEndpoint>) -> Home {
        let places: Arc<dyn LocusPlaces> = Arc::new(self.clone());
        Home::at(self.at(ONE), (own, Some(places)), None, |parts| {
            (AllowGate::default().sanctum(parts), None)
        })
    }

    /// The same of whoever is signed in there.
    async fn within(&self, folder: &Path, nth: u8, own: Option<LocusEndpoint>) -> Home {
        self.opens_in(folder, nth, own).signed_in().await
    }

    /// The home in `folder`, by each opening of which each node knows it by
    /// another secret.
    fn opens_in(&self, folder: &Path, nth: u8, own: Option<LocusEndpoint>) -> Home {
        for (at, (homes, _)) in self.state().nodes.values().enumerate() {
            homes.has(usual(), [10 * nth + u8::try_from(at).unwrap(); 32]);
        }
        let places: Arc<dyn LocusPlaces> = Arc::new(self.clone());
        Home::at(self.at(ONE), (own, Some(places)), None, |parts| {
            let opening = opening_in(folder, None, &parts.domains(), &parts.clock).unwrap();
            let base = Foundation::new(opening.store, opening.cap);
            (base.open(parts.ports()), Some(opening.lease))
        })
    }
}

impl LocusPlaces for Group {
    fn place<'a>(
        &'a self,
        handle: &'a str,
        room: Room,
        node: Option<&'a str>,
    ) -> BoxFuture<'a, Result<Placed, NoPlace>> {
        Box::pin(async move {
            assert!(room.memory_bytes > 0 && room.processors > 0);
            let waits = self.state().waits.take();
            if let Some(waits) = waits {
                waits.notified().await;
            }
            let mut state = self.state();
            state.asked.push(Asked::Place {
                handle: handle.to_owned(),
                node: node.map(str::to_owned),
            });
            let at = match node {
                Some(node) => node.to_owned(),
                None => {
                    let mut nodes = state.nodes.keys();
                    let has_room =
                        |it: &&String| !state.full.contains(*it) && !state.gone.contains(*it);
                    nodes.find(has_room).ok_or(NoPlace::Full)?.clone()
                }
            };
            if state.gone.contains(&at) {
                return Err(NoPlace::Unavailable);
            }
            if state.full.contains(&at) {
                return Err(NoPlace::Full);
            }
            state.known.insert(at.clone());
            if state.is_unheard {
                return Err(NoPlace::Unavailable);
            }
            let (homes, backends) = &state.nodes[&at];
            let endpoint = endpoint(homes.root(usual()), backends.address());
            Ok(Placed { node: at, endpoint })
        })
    }

    fn release<'a>(
        &'a self,
        handle: &'a str,
        node: &'a str,
        _memory_bytes: u64,
        last: bool,
    ) -> BoxFuture<'a, bool> {
        Box::pin(async move {
            let mut state = self.state();
            state.asked.push(Asked::Release {
                handle: handle.to_owned(),
                node: node.to_owned(),
                last,
            });
            if last {
                state.known.remove(node);
            }
            true
        })
    }
}

/// Somebody else of the same home.
fn as_the(home: &mut Home, nth: usize) {
    home.me = people().seated[nth];
    home.who = person(home.me);
}

#[tokio::test]
async fn an_athanor_is_placed_once_and_then_there() {
    let group = Group::new().await;
    let home = group.home();
    home.creates(&shell()).await.unwrap();
    let session = home.opens("shell").await.unwrap();
    home.types("shell", session, "typed").await.unwrap();
    assert_eq!(group.at(ONE).running().len(), 1);
    // Whatever is opened beside it is at the same place, which is asked for once.
    home.opens("shell").await.unwrap();
    assert_eq!(group.named(), [None]);
    let Asked::Place { handle, .. } = &group.asked()[0] else {
        panic!("a place is asked for")
    };
    // It says nothing of whom or what it is for.
    let drawn = handle.strip_prefix("h_").unwrap();
    assert!(drawn.len() == 32 && drawn.bytes().all(|b| b.is_ascii_hexdigit()));
    for of in [
        home.athanor().to_string(),
        home.me.to_string(),
        usual().to_string(),
    ] {
        assert!(!of.contains(drawn) && !handle.contains(&of));
    }
    // Another athanor is asked for by itself.
    let mut home = home;
    as_the(&mut home, 1);
    home.creates(&shell()).await.unwrap();
    group.is_full(ONE, true);
    home.opens("shell").await.unwrap();
    assert_eq!(group.named(), [None, None]);
    assert_eq!(group.at(OTHER).running().len(), 1);
}

/// What an athanor keeps is on one node. While that has no room, or is not to be
/// had, its programs do not run, however much there is elsewhere; and they never
/// begin on another.
#[tokio::test]
async fn an_athanor_runs_where_its_disk_is_or_nowhere() {
    let (group, folder) = (Group::new().await, Folder::new());
    let home = group.within(&folder, 1, None).await;
    home.signs_for(&shell(), false).await;
    home.opens("shell").await.unwrap();
    home.gives_up().await;
    let kept = read_by_hand(&folder, "SELECT node_id FROM opus_disks");
    assert_eq!(kept[0][0].1, ONE);

    let home = group.within(&folder, 2, None).await;
    home.opus.settle().await.unwrap();
    group.is_full(ONE, true);
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "no_place"));
    group.is_full(ONE, false);
    group.is_gone(ONE, true);
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "locus_unavailable"));
    group.is_gone(ONE, false);
    home.opens("shell").await.unwrap();
    let there = Some(ONE.to_owned());
    assert_eq!(group.named(), [None, there.clone(), there.clone(), there]);
    assert!(group.at(OTHER).running().is_empty() && group.at(OTHER).kept().is_empty());
    assert_eq!(group.at(ONE).kept().len(), 1);
}

/// What was kept with the home's own Locus is there still once the home is hosted
/// by whoever has nodes, and who keeps nothing yet is placed.
#[tokio::test]
async fn what_the_homes_own_locus_has_stays_there() {
    let (group, folder) = (Group::new().await, Folder::new());
    let own = FakeBackends::serve().await;
    own.plays("the-shell", || echoes);
    let at = own.address();
    let home = Home::within(&folder, own, at.clone()).await;
    home.signs_for(&shell(), false).await;
    home.opens("shell").await.unwrap();
    let own = home.gives_up().await;

    let its = || Some(endpoint(own.root(), at.clone()));
    let mut home = group.within(&folder, 1, its()).await;
    home.opus.settle().await.unwrap();
    home.opens("shell").await.unwrap();
    assert_eq!(group.named(), []);
    assert_eq!(own.running().len(), 1);
    home.gives_up().await;

    // And one that a node has is not looked for with the home's own.
    let another = Folder::new();
    home = group.within(&another, 2, its()).await;
    home.signs_for(&shell(), false).await;
    home.opens("shell").await.unwrap();
    assert_eq!(group.named(), [None]);
    home.gives_up().await;
    let at = own.address();
    let home = Home::within(&another, own, at).await;
    home.opus.settle().await.unwrap();
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "locus_unavailable"));
    assert!(home.backends.running().is_empty(), "nothing began there");
}

/// A place is let go of once nothing is there, the last of a node's as the last,
/// and is asked for again by name.
#[tokio::test(start_paused = true)]
async fn a_place_is_let_go_of_once_nothing_is_there() {
    let group = Group::new().await;
    let mut home = group.home();
    home.opus.start();
    let _speaks = home.runs("opus.programs");
    let stop = home.runs("opus.places");
    let mut open = Vec::new();
    for nth in [0, 1] {
        as_the(&mut home, nth);
        home.creates(&shell()).await.unwrap();
        open.push(home.opens("shell").await.unwrap());
    }
    // However long it is used.
    tokio::time::sleep(Duration::from_secs(3_600)).await;
    assert_eq!(group.released(), []);
    as_the(&mut home, 0);
    home.closes("shell", open[0]).await.unwrap();
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(group.released(), [], "somebody may come back");
    tokio::time::sleep(Duration::from_secs(90)).await;
    assert_eq!(group.released(), [(ONE.to_owned(), false)]);
    as_the(&mut home, 1);
    home.closes("shell", open[1]).await.unwrap();
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert_eq!(group.released()[1..], [(ONE.to_owned(), true)]);
    assert!(group.state().known.is_empty());

    // The node knows it by another secret from then on, and it is the same.
    group.state().nodes[ONE].0.has(usual(), [7; 32]);
    home.opens("shell").await.unwrap();
    let there = Some(ONE.to_owned());
    assert_eq!(group.named(), [None, None, there]);
    // A home that closes gives up what it has.
    stop.cancel();
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(group.released()[2..], [(ONE.to_owned(), true)]);
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "locus_unavailable"));
}

/// A node that knows the home by another secret than it was placed by, as one does
/// that was set up anew, is asked for the place again: once something was refused
/// there, the next that is begun begins.
#[tokio::test]
async fn a_node_that_knows_the_home_by_it_no_more_is_asked_again() {
    let there = || Some(ONE.to_owned());
    let group = Group::new().await;
    let home = group.home();
    home.creates(&shell()).await.unwrap();
    let lost = home.opens("shell").await.unwrap();
    group.state().nodes[ONE].0.has(usual(), [7; 32]);
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "programs_unavailable"));
    let open = home.opens("shell").await.unwrap();
    home.types("shell", open, "typed").await.unwrap();
    assert_eq!(group.named(), [None, there()]);
    // Its service is the same, and runs nothing of what it ran by the other.
    let no = home.types("shell", lost, "typed").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "session_ended"));
    assert_eq!(group.at(ONE).running().len(), 1);

    // The same where it took the greeting, and nothing after it.
    let group = Group::new().await;
    let home = group.home();
    home.creates(&shell()).await.unwrap();
    group
        .at(ONE)
        .refuses(Operation::Reconcile, Code::Unauthorized);
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "programs_unavailable"));
    home.opens("shell").await.unwrap();
    assert_eq!(group.named(), [None, there()]);
}

/// A program whose service started again is made ready once more. Meanwhile its
/// node may come to know the home by another secret, by which somebody else of the
/// home is placed there. It is ready where they are then, and is opened there.
#[tokio::test]
async fn a_program_is_opened_where_it_was_made_ready() {
    let group = Group::new().await;
    let mut home = group.home();
    for nth in [1, 0] {
        as_the(&mut home, nth);
        home.creates(&shell()).await.unwrap();
    }
    let node = group.at(ONE);
    node.holds(Operation::Sync);
    let other = person(people().seated[1]);
    let meanwhile = async {
        node.until_heard(Operation::Sync).await;
        // It is greeted again for that.
        let lets_go = node.holds_until(Operation::Reconcile);
        node.refuses_held(Operation::Sync, Code::StaleBoot);
        node.until_heard(Operation::Reconcile).await;
        group.state().nodes[ONE].0.has(usual(), [7; 32]);
        let opened = home.acts_as(&other, raw(&opening("shell"))).await;
        opened.unwrap();
        lets_go();
    };
    let (session, ()) = tokio::join!(home.opens("shell"), meanwhile);
    home.types("shell", session.unwrap(), "typed")
        .await
        .unwrap();
    assert_eq!(group.named(), [None, None]);
    assert_eq!(group.at(ONE).running().len(), 2);
}

/// The same where what is heard last is of the client that is no more: that its
/// service runs the program, or has its scrolls. The start of the service is the
/// same, and nothing is ready there by the other secret.
#[tokio::test]
async fn a_program_is_made_ready_again_for_whoever_opens_it() {
    for last in [Operation::Sync, Operation::PacksHold] {
        let group = Group::new().await;
        let mut home = group.home();
        as_the(&mut home, 1);
        home.creates(&shell()).await.unwrap();
        as_the(&mut home, 0);
        let node = group.at(ONE);
        FakeBrain::plays(&node, "cyfr-claude-code");
        let thinker = json!({
            "program": "thinker", "way": "brain", "command": "cyfr-claude-code",
            "folder": { "kept": { "megabytes": 64 } },
        });
        home.creates(&thinker).await.unwrap();
        home.has_scrolls(&[("s:local.sums:1.0.0", &[packs::SKILL])])
            .await;
        let lets_go = node.holds_until(last);
        let other = person(people().seated[1]);
        let meanwhile = async {
            node.until_heard(last).await;
            group.state().nodes[ONE].0.has(usual(), [7; 32]);
            let opened = home.acts_as(&other, raw(&opening("shell"))).await;
            opened.unwrap();
            lets_go();
        };
        let (session, ()) = tokio::join!(home.opens("thinker"), meanwhile);
        session.unwrap();
        // The other's and this one, once.
        assert_eq!(group.at(ONE).running().len(), 2);
        assert_eq!(group.named(), [None, None]);
    }
}

/// The same where the place is another's before the service was told of the
/// program at all: it is made ready there and opened there, and goes on past its
/// lease as whatever else runs there does.
#[tokio::test]
async fn a_program_is_renewed_where_it_was_made_ready() {
    let (group, folder) = (Group::new().await, Folder::new());
    let places: Arc<dyn LocusPlaces> = Arc::new(group.clone());
    let mut home = Home::at(group.at(ONE), (None, Some(places)), None, |parts| {
        let opening = opening_in(&folder, None, &parts.domains(), &parts.clock).unwrap();
        let base = Foundation::new(opening.store, opening.cap);
        (AllowGate::default().over(base, parts), Some(opening.lease))
    });
    for nth in [1, 0] {
        as_the(&mut home, nth);
        home.creates(&shell()).await.unwrap();
    }
    let _speaks = home.speaks();
    // Whatever was handed to the writer is done.
    let is_written = async || {
        let none = home.sanctum.store();
        let none = none.write(arca::Lane::Normal, |_| Ok::<_, Refusal>(()));
        none.await.unwrap();
    };
    let store = home.sanctum.store();
    let mut opens = std::pin::pin!(home.opens("shell"));
    // Once it is written down it reads what the program is given, and tells the
    // service then. It goes on only while the writer is at something else, so
    // whatever it asks of that is not answered before it waits.
    loop {
        is_written().await;
        let is_written_down = home.lists().await[0]["sessions"] != json!([]);
        let (lets_go, waits) = std::sync::mpsc::channel();
        let mut keeps = std::pin::pin!(store.write(arca::Lane::Normal, move |_| {
            waits.recv().unwrap();
            Ok::<_, Refusal>(())
        }));
        assert!(stops(&mut keeps, 0).await.is_none());
        assert!(stops(&mut opens, 0).await.is_none());
        lets_go.send(()).unwrap();
        // It may have taken the writer longer than anything should.
        drop(keeps.await);
        if is_written_down {
            break;
        }
    }
    is_written().await;
    group.state().nodes[ONE].0.has(usual(), [7; 32]);
    let other = person(people().seated[1]);
    let opened = home.acts_as(&other, raw(&opening("shell"))).await;
    opened.unwrap();
    let session = opens.await.unwrap();
    home.types("shell", session, "typed").await.unwrap();
    // Each renewal is on a socket, which a clock that is ahead does not wait for.
    let node = group.at(ONE);
    for _ in 0..7 {
        node.holds(Operation::Renew);
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(5)).await;
        tokio::time::resume();
        // Nothing else ends this wait where the home renews no more. A lease is over
        // after 15 seconds, so a slow machine does not come this far.
        let heard = node.until_heard(Operation::Renew);
        let heard = tokio::time::timeout(Duration::from_secs(60), heard).await;
        heard.expect("nothing is renewed any more");
        node.lets_go(Operation::Renew);
        node.until_answered(Operation::Renew).await;
        home.types("shell", session, "typed").await.unwrap();
    }
    assert_eq!(group.at(ONE).running().len(), 2);
}

/// What runs on such a node begins nothing that would ask for the place, and its
/// lease is refused. It is asked for all the same, so whoever comes next finds it.
/// Whoever asks about the program first, its person reads that what ran it started
/// again: nothing made room.
#[tokio::test(start_paused = true)]
async fn a_place_in_use_is_asked_for_again_by_itself() {
    for how in ["left alone", "watched", "typed into"] {
        // As the secret changes at one moment of the leases and at another.
        for after in [0, 1_700, 3_400] {
            let group = Group::new().await;
            let home = group.home();
            home.opus.start();
            let _speaks = home.runs("opus.programs");
            let _places = home.runs("opus.places");
            home.creates(&shell()).await.unwrap();
            let lost = home.opens("shell").await.unwrap();
            let mut shown = home.watches("shell", lost, None).await.unwrap();
            tokio::time::sleep(Duration::from_millis(after)).await;
            group.state().nodes[ONE].0.has(usual(), [7; 32]);
            let goes_on = async {
                match how {
                    "watched" => while !shows(&mut shown).await.starts_with("ended") {},
                    "typed into" => loop {
                        // What is refused meanwhile is typed again.
                        drop(home.types("shell", lost, "typed").await);
                        tokio::time::sleep(Duration::from_millis(700)).await;
                    },
                    _ => {}
                }
                std::future::pending::<()>().await;
            };
            tokio::select! {
                () = goes_on => {}
                () = tokio::time::sleep(Duration::from_secs(40)) => {}
            }
            assert_eq!(group.named(), [None, Some(ONE.to_owned())], "{how}");
            let why = "The part of CYFR that runs programs was restarted.".to_owned();
            let ended = ("ended".to_owned(), Some(why));
            assert_eq!(home.stands().await, ended, "{how}, after {after}");
            let no = home.types("shell", lost, "typed").await.unwrap_err();
            assert_eq!(refused(&no), (Class::Conflict, "session_ended"));
            home.opens("shell").await.unwrap();
            assert_eq!(group.released(), []);
        }
    }
}

/// What a node says of its service holds for that alone. One that calls its start
/// what another does, which it says to whoever asks, takes nothing from that one:
/// not as the leases are renewed, nor as it starts again, nor as it knows the home
/// by another secret.
#[tokio::test(start_paused = true)]
async fn a_node_that_takes_anothers_name_ends_nothing_there() {
    for starts_again in [true, false] {
        let group = Group::new().await;
        let mut home = group.home();
        home.opus.start();
        let _speaks = home.runs("opus.programs");
        let _places = home.runs("opus.places");
        home.creates(&shell()).await.unwrap();
        let mine = home.opens("shell").await.unwrap();
        group.is_full(ONE, true);
        group.at(OTHER).starts_again_as(group.at(ONE).boot());
        as_the(&mut home, 1);
        home.creates(&shell()).await.unwrap();
        let theirs = home.opens("shell").await.unwrap();
        let both = async |home: &mut Home| {
            as_the(home, 0);
            home.types("shell", mine, "typed").await.unwrap();
            as_the(home, 1);
            home.types("shell", theirs, "typed").await
        };
        tokio::time::sleep(Duration::from_secs(40)).await;
        both(&mut home).await.unwrap();
        if starts_again {
            group.at(OTHER).starts_again();
        } else {
            group.state().nodes[OTHER].0.has(usual(), [7; 32]);
        }
        both(&mut home).await.unwrap_err();
        tokio::time::sleep(Duration::from_secs(40)).await;
        let no = both(&mut home).await.unwrap_err();
        assert_eq!(refused(&no), (Class::Conflict, "session_ended"));
        assert_eq!(group.at(ONE).running().len(), 1);
    }
}

/// A place whose first use comes to nothing is let go of as well.
#[tokio::test(start_paused = true)]
async fn a_place_where_nothing_began_is_let_go_of() {
    let group = Group::new().await;
    let home = group.home();
    home.opus.start();
    let _places = home.runs("opus.places");
    home.creates(&shell()).await.unwrap();
    group.at(ONE).is_down(true);
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "programs_unavailable"));
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert_eq!(group.released(), [(ONE.to_owned(), true)]);
}

/// One node that does not answer keeps nobody on another waiting: neither their
/// leases nor what they close.
#[tokio::test(start_paused = true)]
async fn a_node_that_is_gone_takes_nothing_from_another() {
    let group = Group::new().await;
    let mut home = group.home();
    home.opus.start();
    let _speaks = home.runs("opus.programs");
    home.creates(&shell()).await.unwrap();
    let lost = home.opens("shell").await.unwrap();
    group.is_full(ONE, true);
    as_the(&mut home, 1);
    home.creates(&shell()).await.unwrap();
    let open = home.opens("shell").await.unwrap();
    group.is_gone(ONE, true);
    // Far longer than any lease lasts.
    for _ in 0..20 {
        tokio::time::sleep(Duration::from_secs(10)).await;
        home.types("shell", open, "typed").await.unwrap();
    }
    as_the(&mut home, 0);
    home.closes("shell", lost).await.unwrap();
    as_the(&mut home, 1);
    home.closes("shell", open).await.unwrap();
    let ends = group.at(OTHER);
    tokio::time::timeout(Duration::from_secs(60), ends.until_running(0))
        .await
        .expect("it is ended though the other node says nothing");
}

/// What a program on a node asks its provider goes there and back like any
/// other's.
#[tokio::test]
async fn a_program_on_a_node_asks_its_provider_from_there() {
    let group = Group::new().await;
    let asks = keys::request("r1", "/v1/messages", 2);
    let of = keys::Keyed::placed(group.at(ONE), Arc::new(group.clone()), asks).await;
    of.is_answered(b"{}");
    let _brain = of.asks().await;
    assert_eq!(of.why().await, None);
    assert_eq!(group.at(ONE).running().len(), 1);
}

/// On a node each person's programs run in a machine. One of which nothing is said
/// is given nothing, whether or not it is said to have ended.
#[tokio::test]
async fn a_program_on_a_node_is_in_a_machine_that_is_vouched_for() {
    for as_ended in [false, true] {
        let group = Group::new().await;
        let home = group.home();
        home.creates(&shell()).await.unwrap();
        group.at(ONE).hides_vms(as_ended);
        let opened = home.opens("shell").await;
        let no = match opened {
            Ok(session) => home.types("shell", session, "typed").await.unwrap_err(),
            Err(no) => no,
        };
        assert_eq!(refused(&no), (Class::Conflict, "session_ended"));
        let running = group.at(ONE).running();
        assert!(
            running
                .iter()
                .all(|it| group.at(ONE).told(&it.0).is_empty())
        );
    }
}

/// Erases whose home it is, until nothing is left of them in its file.
async fn erases(home: &Home, folder: &Path) {
    let hears = home.runs("opus.purge");
    sanctum::testing::purging(&home.sanctum, home.me).await;
    while !read_by_hand(folder, "SELECT 1 FROM opus_programs").is_empty() {
        tokio::time::sleep(Duration::from_millis(2)).await;
    }
    hears.cancel();
}

/// An athanor that was erased while a place was had for it, or while its program
/// was started there, has no disk any more that anybody knows of. The place goes
/// back, and what the home was known by there with it.
#[tokio::test]
async fn nothing_is_written_down_of_an_athanor_that_was_erased_meanwhile() {
    for is_there in [false, true] {
        let (group, folder) = (Group::new().await, Folder::new());
        let home = group.within(&folder, 1, None).await;
        home.signs_for(&shell(), false).await;
        let waits = Arc::new(Notify::new());
        home.opus.start();
        if is_there {
            group.at(ONE).holds(Operation::Open);
        } else {
            group.state().waits = Some(waits.clone());
        }
        let erased = async {
            if is_there {
                group.at(ONE).until_heard(Operation::Open).await;
            }
            while group.state().waits.is_some() {
                tokio::time::sleep(Duration::from_millis(2)).await;
            }
            erases(&home, &folder).await;
            group.at(ONE).lets_go(Operation::Open);
            waits.notify_one();
        };
        let (opened, ()) = tokio::join!(home.opens("shell"), erased);
        opened.unwrap_err();
        let disks = read_by_hand(&folder, "SELECT 1 FROM opus_disks");
        assert!(disks.is_empty(), "{is_there}");
        if !is_there {
            let given_back = async {
                while group.released().is_empty() {
                    tokio::time::sleep(Duration::from_millis(2)).await;
                }
            };
            let given_back = tokio::time::timeout(Duration::from_secs(10), given_back).await;
            given_back.expect("nobody has it");
            assert_eq!(group.released(), [(ONE.to_owned(), true)]);
            assert!(group.state().known.is_empty());
        }
        home.gives_up().await;
    }
}

/// A place that was had, and of which the home never heard, is given back where the
/// home knows its node: as the last there, unless somebody has one.
#[tokio::test]
async fn a_place_nobody_heard_of_is_given_back() {
    let (group, folder) = (Group::new().await, Folder::new());
    let home = group.within(&folder, 1, None).await;
    home.signs_for(&shell(), false).await;
    home.opens("shell").await.unwrap();
    home.gives_up().await;
    let home = group.within(&folder, 2, None).await;
    home.opus.settle().await.unwrap();
    group.state().known.clear();
    group.state().is_unheard = true;
    home.opens("shell").await.unwrap_err();
    let given_back = async {
        while !group.state().known.is_empty() || group.released().is_empty() {
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
    };
    let given_back = tokio::time::timeout(Duration::from_secs(10), given_back).await;
    given_back.expect("nobody has it");
    assert_eq!(group.released(), [(ONE.to_owned(), true)]);
    home.gives_up().await;
}

/// What is left on a node while that is being rid of what was left before is not
/// forgotten with it.
#[tokio::test]
async fn what_is_left_while_a_node_is_cleared_is_cleared_after() {
    let (group, folder) = (Group::new().await, Folder::new());
    let home = group.within(&folder, 1, None).await;
    for program in ["shell", "another"] {
        let mut args = shell();
        args["program"] = json!(program);
        home.signs_for(&args, false).await;
        home.opens(program).await.unwrap();
    }
    let node = group.at(ONE);
    assert_eq!(node.kept().len(), 2);
    node.holds(Operation::RetireHome);
    let _speaks = home.speaks();
    home.deletes("shell").await.unwrap();
    // The folder of the first is on its way out.
    node.until_heard(Operation::RetireHome).await;
    home.deletes("another").await.unwrap();
    node.lets_go(Operation::RetireHome);
    let left = "SELECT 1 FROM opus_disks_left";
    let gone = async {
        while !node.kept().is_empty() || !read_by_hand(&folder, left).is_empty() {
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
    };
    let gone = tokio::time::timeout(Duration::from_secs(20), gone).await;
    gone.expect("the node is rid of both");
    home.gives_up().await;
}

/// What an erased athanor had on a node is removed there, also where the node is
/// not to be had at first. Nothing is written down of whose it was.
#[tokio::test]
async fn a_node_is_rid_of_an_athanor_that_was_erased() {
    let (group, folder) = (Group::new().await, Folder::new());
    let home = group.within(&folder, 1, None).await;
    home.signs_for(&shell(), false).await;
    home.opens("shell").await.unwrap();
    assert_eq!(group.at(ONE).kept().len(), 1);
    home.opus.start();
    group.is_gone(ONE, true);
    let hears = home.runs("opus.purge");
    sanctum::testing::purging(&home.sanctum, home.me).await;
    let athanor = home.athanor().to_string();
    let left = "SELECT node_id FROM opus_disks_left";
    while read_by_hand(&folder, left).is_empty() {
        tokio::time::sleep(Duration::from_millis(2)).await;
    }
    hears.cancel();
    home.gives_up().await;
    assert!(read_by_hand(&folder, "SELECT 1 FROM opus_disks").is_empty());
    assert!(!format!("{:?}", read_by_hand(&folder, left)).contains(&athanor));

    // The next opening finds what is nobody's there.
    group.is_gone(ONE, false);
    let home = group.opens_in(&folder, 2, None);
    home.opus.settle().await.unwrap();
    let _speaks = home.speaks();
    let gone = async {
        while !group.at(ONE).disks().is_empty() || !read_by_hand(&folder, left).is_empty() {
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
    };
    let gone = tokio::time::timeout(Duration::from_secs(10), gone).await;
    gone.expect("the node is rid of it");
    home.gives_up().await;
}
