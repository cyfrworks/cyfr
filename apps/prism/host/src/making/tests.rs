// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An account is made whole or not at all, whatever fails on the way, wherever the
//! process ends and whoever closes what.

use std::collections::BTreeMap;
use std::sync::Mutex;

use prima::b64;
use prima::identity::registry::LIFETIME_MS;
use prima::testkit::{integer, own_vectors, text};

use prima::identity::{Key, Verifier as _, web_authn::Assertion};

use super::*;
use crate::outside::Wall;
use crate::testkit::{FakeDraw, FakePasskey, directory};

type Json = serde_json::Value;

fn bytes(json: &Json) -> Vec<u8> {
    b64::decode_url(text(json)).unwrap()
}

/// What is drawn, one piece after another, as the vectors have it.
struct Pieces(Mutex<Vec<Vec<u8>>>);

impl Draw for Pieces {
    fn fill(&self, into: &mut [u8]) {
        let next = self.0.lock().unwrap().remove(0);
        into.copy_from_slice(&next);
    }
}

fn at(wall: Wall) -> Now {
    Now { steady: wall, wall }
}

/// The one question among `acts`, and its number.
fn asked(acts: Vec<Act>) -> (u64, Question) {
    let mut asked = acts.into_iter().filter_map(|act| match act {
        Act::Asks { number, question } => Some((number, question)),
        _ => None,
    });
    let one = asked.next().expect("something is asked");
    assert!(asked.next().is_none());
    one
}

fn terms(version: &str) -> Terms {
    Terms {
        version: version.to_owned(),
        title: "Terms".to_owned(),
        text: "# One".to_owned(),
    }
}

/// The entry that a question sends, as it goes out.
fn sent(question: &Question) -> String {
    let (Question::Registers { entry, .. } | Question::Appends { entry, .. }) = question else {
        panic!("{question:?}");
    };
    prima::json::write(&entry.to_json())
}

/// The whole of `sign_up.json`, from the same seed, numbers and times: what goes out is
/// what the account's pages send for it.
#[test]
fn an_account_is_made_as_the_pages_make_it() {
    let vectors = own_vectors("sign_up");
    let of = |name: &str| vectors.section(name).clone();
    let requests = vectors.cases("requests");
    let draw = Pieces(Mutex::new(vec![
        bytes(&of("recovery")["seed"]),
        bytes(&of("registration")["challenge"]),
        bytes(&requests[0]["nonce"]),
        bytes(&requests[1]["nonce"]),
    ]));
    let accounts = Address::parse(text(&of("directory"))).unwrap();
    let account = Identifier::parse(text(&of("identifier"))).unwrap();
    let (begins, makes) = (
        at(integer(&of("times")["genesis"])),
        at(integer(&of("times")["passkey"])),
    );

    let (mut making, acts) = Making::begins(accounts);
    let (number, question) = asked(acts);
    assert!(matches!(question, Question::Terms));
    let version = text(&of("policy_version")).to_owned();
    let offered = Answered::Terms(Ok(terms(&version)));
    making.answered(number, offered, &draw, begins);
    let (number, _) = asked(making.makes(" @Ada ", &version));
    let acts = making.answered(number, Answered::Holder(Ok(None)), &draw, begins);
    let make = acts.into_iter().find_map(|act| match act {
        Act::Make(make) => Some(make),
        _ => None,
    });
    let make = make.unwrap();
    assert_eq!((&*make.site, &*make.name), ("cyfr.run", "@ada"));
    assert_eq!(b64::encode_url(&make.user_id), text(&of("user_id")));
    assert_eq!(
        make.challenge.to_vec(),
        bytes(&of("registration")["challenge"])
    );
    let made = Made {
        credential_id: bytes(&of("registration")["credential_id"]),
        attestation: bytes(&of("registration")["attestation"]),
        client_data: bytes(&of("registration")["client_data"]),
    };
    making.made(&Digest::from_bytes(make.challenge), Ok(made), makes);
    let MakingStep::Code {
        code: Some(code), ..
    } = making.says()
    else {
        panic!("{:?}", making.says());
    };
    assert_eq!(code.as_str(), text(&of("code")));

    making.saved();
    let acts = making.goes();
    let Act::Keep(Some(begun)) = &acts[0] else {
        panic!("{acts:?}");
    };
    assert_eq!(begun.account(), account);
    // What is written down opens the account to nobody.
    let seed = text(&of("recovery")["seed"]).to_owned();
    let down = prima::json::write(&begun.to_json());
    assert!(!down.contains(&seed) && !down.contains(code.as_str()));
    let entries = vectors.texts("entries");
    let (number, question) = asked(making.is_written(true));
    assert_eq!(sent(&question), entries[0]);
    let wrote = || Answered::Wrote(Ok(()));
    let (number, question) = asked(making.answered(number, wrote(), &draw, makes));
    assert_eq!(sent(&question), entries[1]);
    let acts = making.answered(number, wrote(), &draw, makes);
    assert!(matches!(&acts[..], [Act::Read(it)] if *it == account));
    let log = entries
        .iter()
        .map(|it| prima::json::read(it.as_bytes()).unwrap());
    let directory = Directory::Answered {
        log: log.collect(),
        handle: Called::Nothing,
    };
    let mut asks = asked(making.read(&account, &directory, &draw, makes));
    for case in requests {
        assert_eq!(integer(&case["now"]), makes.wall);
        let (number, Question::Does(signed)) = asks else {
            panic!();
        };
        let (request, went) = signed.into_parts();
        assert_eq!(went, text(&case["bytes"]));
        assert_eq!(request.path(), text(&case["path"]));
        let did = making.answered(number, Answered::Did(Ok(())), &draw, makes);
        if request.operation().name() == "handle.claim" {
            let [Act::Keep(None), Act::IsMade { state, name }] = &did[..] else {
                panic!("{did:?}");
            };
            assert_eq!((state.identifier, name.as_str()), (account, "ada"));
            return;
        }
        asks = asked(did);
    }
    panic!("nobody has the name");
}

// ----- Every order.

/// What becomes of something that is sent.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Fate {
    Done,
    /// It is done, and the answer is lost.
    Lost,
    /// It does not arrive.
    Unsent,
    /// The process ends before it is answered, and it is done all the same.
    EndsAfter,
    /// The same, and it does not arrive.
    EndsBefore,
    TooOften,
}

const FATES: [Fate; 6] = [
    Fate::Done,
    Fate::Lost,
    Fate::Unsent,
    Fate::EndsAfter,
    Fate::EndsBefore,
    Fate::TooOften,
];

/// What they do at the page, or what another does meanwhile, before it goes on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Meanwhile {
    Nothing,
    /// Somebody else gets the name.
    TakesName,
    /// There are newer terms.
    NewTerms,
    /// The system's window is closed once.
    ClosesWindow,
    /// Another passkey answers once.
    OtherPasskey,
}

const MEANWHILE: [Meanwhile; 5] = [
    Meanwhile::Nothing,
    Meanwhile::TakesName,
    Meanwhile::NewTerms,
    Meanwhile::ClosesWindow,
    Meanwhile::OtherPasskey,
];

/// An account service, and the computer that somebody new is at.
struct World {
    draw: FakeDraw,
    now: Now,
    making: Option<Making>,
    /// The record on the disk, which a start finds.
    kept: Option<Box<Begun>>,
    passkey: Option<FakePasskey>,
    log: Vec<Value>,
    accepted: Vec<String>,
    names: BTreeMap<String, Identifier>,
    terms: String,
    /// All that the registry was sent, as it was sent.
    went: Vec<String>,
    /// What becomes of what is sent next, and what happens meanwhile, in this order.
    fates: Vec<Fate>,
    meanwhile: Vec<Meanwhile>,
    /// The terms that they had before them and accepted.
    agreed: Vec<String>,
    /// Whether a name was claimed, and nobody knows what came of it.
    is_claimed: bool,
    /// How often they were asked for their passkey since the process started last, and
    /// how often at the most by what its page said then.
    touches: u32,
    most: u32,
    is_in: Option<String>,
    is_over: bool,
}

const ADA: &str = "ada";

fn somebody() -> Identifier {
    Identifier::from_user_id(&b64::encode_url(&[9; 32])).unwrap()
}

impl World {
    fn new(fates: &[Fate], meanwhile: &[Meanwhile]) -> Self {
        Self {
            draw: FakeDraw::default(),
            now: at(1_000_000),
            making: None,
            kept: None,
            passkey: None,
            log: Vec::new(),
            accepted: Vec::new(),
            names: BTreeMap::new(),
            terms: "v1".to_owned(),
            went: Vec::new(),
            fates: fates.to_vec(),
            meanwhile: meanwhile.to_vec(),
            agreed: Vec::new(),
            is_claimed: false,
            touches: 0,
            most: 0,
            is_in: None,
            is_over: false,
        }
    }

    fn making(&mut self) -> &mut Making {
        self.making.as_mut().unwrap()
    }

    /// The process ends, and another starts.
    fn restarts(&mut self) {
        self.making = None;
        (self.touches, self.is_claimed) = (0, false);
        if let Some(begun) = self.kept.clone() {
            // As the disk has it.
            let begun = Begun::read(&begun.to_json()).unwrap();
            let (making, acts) = Making::goes_on_with(directory(), begun);
            let MakingStep::Finish { touches, .. } = making.says() else {
                panic!("{:?}", making.says());
            };
            self.most = touches.into();
            self.making = Some(making);
            self.does(acts);
        }
    }

    fn happens(&mut self) -> Meanwhile {
        if self.meanwhile.is_empty() {
            return Meanwhile::Nothing;
        }
        let happens = self.meanwhile.remove(0);
        match happens {
            Meanwhile::TakesName => {
                self.names.entry(ADA.to_owned()).or_insert_with(somebody);
            }
            Meanwhile::NewTerms => "v2".clone_into(&mut self.terms),
            _ => {}
        }
        happens
    }

    fn fate(&mut self) -> Fate {
        if self.fates.is_empty() {
            Fate::Done
        } else {
            self.fates.remove(0)
        }
    }

    fn does(&mut self, acts: Vec<Act>) {
        for act in acts {
            match act {
                Act::Show | Act::Say(_) | Act::Copy(_) => {}
                Act::Keep(begun) => self.kept = begun,
                Act::IsMade { state, name } => {
                    assert_eq!(self.names.get(&name), Some(&state.identifier));
                    assert_eq!(self.log.len(), 2);
                    (self.making, self.is_in) = (None, Some(name));
                }
                Act::IsOver => (self.making, self.is_over) = (None, true),
                Act::Asks { number, question } => {
                    self.happens();
                    self.asks(number, question);
                }
                Act::Read(account) => self.reads(&account),
                Act::Make(make) => {
                    let passkey = FakePasskey::new(1);
                    let (number, now) = (Digest::from_bytes(make.challenge), self.now);
                    let came = match self.happens() {
                        Meanwhile::ClosesWindow => Err(Ungiven::Closed),
                        _ => Ok(passkey.made(&make)),
                    };
                    self.passkey = Some(passkey);
                    let acts = self.making().made(&number, came, now);
                    self.does(acts);
                }
                Act::Ask(ask) => {
                    self.touches += 1;
                    let passkey = self.passkey.as_ref().unwrap();
                    assert_eq!(ask.by.as_deref(), Some(passkey.id()));
                    let user_id = *self.kept.as_ref().unwrap().account().bytes();
                    let gives = |passkey: &FakePasskey| Ok(passkey.gives(&user_id, &ask.challenge));
                    let given = gives(passkey);
                    let happens = self.happens();
                    let came = match happens {
                        Meanwhile::ClosesWindow => Err(Ungiven::Closed),
                        Meanwhile::OtherPasskey => gives(&FakePasskey::new(2)),
                        _ => given,
                    };
                    let now = self.now;
                    let acts = self.making().given(&ask.challenge, came, now);
                    self.does(acts);
                }
            }
        }
    }

    /// The service does it or does not, and the host hears of that or does not.
    fn asks(&mut self, number: u64, question: Question) {
        // Nothing is sent that the disk does not have.
        let is_public = matches!(question, Question::Terms | Question::Holder(_));
        assert!(is_public || self.kept.is_some(), "{question:?}");
        let fate = self.fate();
        let arrives = !matches!(fate, Fate::Unsent | Fate::EndsBefore | Fate::TooOften);
        let (too_often, nothing) = (fate == Fate::TooOften, fate != Fate::Done);
        macro_rules! came {
            ($done:expr) => {{
                let done = if arrives { Some($done) } else { None };
                match done {
                    _ if too_often => Err(Undone::TooOften(Some(7))),
                    Some(done) if !nothing => done,
                    _ => Err(Undone::Nothing),
                }
            }};
        }
        let came = match question {
            Question::Terms => Answered::Terms(came!(Ok(terms(&self.terms)))),
            Question::Holder(name) => {
                self.is_claimed &= fate != Fate::Done;
                Answered::Holder(came!(Ok(self.names.get(&name.to_string()).copied())))
            }
            Question::Registers { entry, .. } | Question::Appends { entry, .. } => {
                Answered::Wrote(came!(self.writes(&entry)))
            }
            Question::Does(signed) => {
                let (request, went) = signed.into_parts();
                assert!(!self.went.contains(&went), "it is sent twice");
                if matches!(request.operation(), Operation::Claim { .. }) {
                    assert!(!self.is_claimed, "it is asked first whose it is");
                    self.is_claimed = matches!(fate, Fate::Lost | Fate::Unsent);
                }
                self.is_signed(&request, &went);
                self.went.push(went);
                Answered::Did(came!(self.registry_does(&request)))
            }
        };
        if matches!(fate, Fate::EndsAfter | Fate::EndsBefore) {
            return self.restarts();
        }
        let now = self.now;
        let making = self.making.as_mut().unwrap();
        let acts = making.answered(number, came, &self.draw, now);
        self.does(acts);
    }

    fn writes(&mut self, entry: &Entry) -> Result<(), Undone<Unwritten>> {
        let value = entry.to_json();
        if self.log.contains(&value) {
            return Ok(());
        }
        assert_eq!(entry.seq, self.log.len() as u64);
        self.log.push(value);
        Ok(())
    }

    /// The registry holds what it is sent to the account's log.
    fn is_signed(&self, request: &Request, went: &str) {
        let state = State::walk(&self.log, &Curves).unwrap();
        let sig = serde_json::from_str::<Json>(went).unwrap()["sig"].clone();
        let signed = request.signing_bytes();
        if let Some(sig) = sig.as_str() {
            let sig = b64::decode_url(sig).unwrap().try_into().unwrap();
            let by = |key| Curves.ed25519(key, signed.as_bytes(), &sig);
            assert!(state.recovery.iter().any(by));
            return;
        }
        let sig = Assertion {
            authenticator_data: bytes(&sig["authenticator_data"]),
            client_data: bytes(&sig["client_data"]),
            signature: bytes(&sig["signature"]),
        };
        let (challenge, home) = (request.challenge(), directory().home());
        let by = |key: &Key| sig.verify(&key.point, &challenge, &home, &Curves).is_ok();
        assert!(state.keys.iter().any(by));
    }

    /// As the registry does it.
    fn registry_does(&mut self, request: &Request) -> Result<(), Undone<Refused>> {
        assert!(request.expires_at() > self.now.wall);
        assert!(request.expires_at() <= self.now.wall + LIFETIME_MS);
        let account = Identifier::of(&Entry::read(&self.log[0]).unwrap());
        match request.operation() {
            Operation::Accept { version } => {
                assert!(self.agreed.contains(version), "nobody read these");
                if *version != self.terms {
                    return Err(Undone::Refused(Refused::PolicyRequired));
                }
                self.accepted.push(version.clone());
            }
            Operation::Claim { name } => {
                let name = name.to_string();
                if self.names.values().any(|it| *it == account) {
                    return Err(Undone::Refused(Refused::HasOther));
                }
                if self.names.contains_key(&name) {
                    return Err(Undone::Refused(Refused::Taken));
                }
                if !self.accepted.contains(&self.terms) {
                    return Err(Undone::Refused(Refused::PolicyRequired));
                }
                self.names.insert(name, account);
            }
        }
        Ok(())
    }

    fn reads(&mut self, account: &Identifier) {
        let fate = self.fate();
        if matches!(fate, Fate::EndsAfter | Fate::EndsBefore) {
            return self.restarts();
        }
        let held = self.names.iter().find(|it| it.1 == account);
        let directory = if fate == Fate::Done {
            Directory::Answered {
                log: self.log.clone(),
                handle: held.map_or(Called::Nothing, |it| Called::Held(it.0.clone())),
            }
        } else {
            Directory::Unreachable
        };
        let now = self.now;
        let making = self.making.as_mut().unwrap();
        let acts = making.read(account, &directory, &self.draw, now);
        self.does(acts);
    }

    /// Its person does what the page has for whoever goes on, or waits.
    fn goes_on(&mut self) {
        let now = self.now;
        let Some(making) = self.making.as_mut() else {
            // It ended before they had anything to lose.
            let (making, acts) = Making::begins(directory());
            self.making = Some(making);
            return self.does(acts);
        };
        let says = making.says();
        let acts = match says {
            MakingStep::Name {
                terms: Some(terms), ..
            } => {
                let name = if self.names.contains_key(ADA) {
                    "ada-2"
                } else {
                    ADA
                };
                {
                    self.agreed.push(terms.version.clone());
                    making.makes(name, &terms.version)
                }
            }
            MakingStep::Code { .. } => making.saved(),
            MakingStep::Saved { .. } => {
                let acts = making.goes();
                self.does(acts);
                self.making().is_written(true)
            }
            MakingStep::Another { .. } => making.renames("ada-2"),
            MakingStep::Terms { terms, .. } => {
                self.agreed.push(terms.version.clone());
                making.agrees(&terms.version, &self.draw, now)
            }
            MakingStep::Finish { .. } => making.continues(&self.draw, now),
            MakingStep::Name { .. } | MakingStep::Working { .. } => {
                let due = making.due().expect("it goes on by itself");
                self.now = at(now.wall + due.saturating_sub(now.steady).max(1));
                let now = self.now;
                let making = self.making.as_mut().unwrap();
                making.tick(&self.draw, now)
            }
            MakingStep::Passkey { .. } | MakingStep::Failed { .. } => panic!("{says:?}"),
        };
        self.does(acts);
        // Too often for them, too.
        self.now = at(self.now.wall + 8_000);
    }

    fn runs(&mut self) {
        for _ in 0..60 {
            if self.is_in.is_some() || self.is_over {
                return;
            }
            self.goes_on();
        }
        panic!(
            "they get nowhere: {:?}",
            self.making.as_ref().map(Making::says)
        );
    }
}

/// Every order of a few things that can go wrong, one after another.
fn orders<T: Copy>(all: &[T], many: usize) -> Vec<Vec<T>> {
    (0..many).fold(vec![Vec::new()], |orders, _| {
        let longer = |order: &Vec<T>| {
            let order = order.clone();
            all.iter().map(move |next| {
                let mut order = order.clone();
                order.push(*next);
                order
            })
        };
        orders.iter().flat_map(longer).collect()
    })
}

/// What fails, after so many things that do not.
fn after(well: usize, fates: &[Fate]) -> Vec<Fate> {
    let well = std::iter::repeat_n(Fate::Done, well);
    well.chain(fates.iter().copied()).collect()
}

fn runs(world: &mut World, what: &dyn std::fmt::Debug) {
    let ran = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| world.runs()));
    assert!(ran.is_ok(), "{what:?}");
}

/// Whatever fails, they have one account with one name, and are in, or it is finished
/// already and they sign in as anybody does. Whoever only stopped is asked for no more
/// touches than they were told, which are two at the most.
#[test]
fn an_account_is_made_whole_in_every_order_of_what_fails() {
    // From the first thing on that is asked, and from the last before the name.
    for (well, many) in [(0, 3), (3, 4)] {
        for fates in orders(&FATES, many) {
            let mut world = World::new(&after(well, &fates), &[]);
            runs(&mut world, &(well, &fates));
            let accounts = world.names.len();
            assert_eq!((accounts, world.log.len()), (1, 2), "{fates:?}");
            assert!(world.kept.is_none(), "{fates:?}");
            let stops = [Fate::Done, Fate::EndsAfter, Fate::EndsBefore];
            if fates.iter().all(|it| stops.contains(it)) {
                let (touches, most) = (world.touches, world.most);
                assert!(touches <= most && most <= 2, "{fates:?}");
            }
        }
    }
}

/// The same whatever happens meanwhile, at the system's window or to the name: they end
/// with a name of theirs, and one that is somebody else's by then is not it.
#[test]
fn an_account_is_made_whole_whatever_happens_meanwhile() {
    let fates = [Fate::Done, Fate::Lost, Fate::Unsent, Fate::EndsAfter];
    for well in 4..=5 {
        for (meanwhile, fates) in orders(&MEANWHILE, 2)
            .iter()
            .flat_map(|it| orders(&fates, 3).into_iter().map(move |fates| (it, fates)))
        {
            let calm = std::iter::repeat_n(Meanwhile::Nothing, well);
            let all: Vec<_> = calm.chain(meanwhile.iter().copied()).collect();
            let mut world = World::new(&after(well, &fates), &all);
            runs(&mut world, &(well, meanwhile, &fates));
        }
    }
}

impl World {
    /// One whose entries are in the log, which is to be read back.
    fn to_be_read() -> Self {
        let mut world = Self::new(&after(4, &[Fate::Unsent]), &[]);
        while world.log.len() < 2 {
            world.goes_on();
        }
        world
    }

    fn reads_this(&mut self, log: Vec<Value>) -> MakingStep {
        let account = self.kept.as_ref().unwrap().account();
        self.making().open = Some(Open::Log);
        let handle = Called::Nothing;
        let directory = Directory::Answered { log, handle };
        let (now, making) = (self.now, self.making.as_mut().unwrap());
        making.read(&account, &directory, &self.draw, now);
        making.says()
    }
}

/// It is made once the log, read back, is the two entries that were sent: one of them
/// alone is not it, nor is more than this process could have added, nor another's.
#[test]
fn the_log_that_is_read_back_is_the_one_that_was_sent() {
    let whole = World::to_be_read().log.clone();
    assert_eq!(whole.len(), 2);
    let others = crate::testkit::FakeLog::new(3).values();
    for log in [whole[..1].to_vec(), others, Vec::new()] {
        let says = World::to_be_read().reads_this(log);
        let refused = matches!(
            says,
            MakingStep::Failed {
                why: Unmade::Refused,
                ..
            }
        );
        assert!(refused, "{says:?}");
    }
    let says = World::to_be_read().reads_this(whole);
    assert!(
        matches!(says, MakingStep::Working { trouble: None, .. }),
        "{says:?}"
    );
}

/// A passkey that no account takes is none, and its person is told. Whoever closes the
/// window, or has none there, has lost nothing, and begins with another number.
#[test]
fn a_passkey_is_held_to_what_was_asked_for() {
    let begins = || {
        let mut world = World::new(&[], &[]);
        world.goes_on();
        let acts = world.making().makes(ADA, "v1");
        let (number, _) = asked(acts);
        let now = world.now;
        let making = world.making.as_mut().unwrap();
        let acts = making.answered(number, Answered::Holder(Ok(None)), &world.draw, now);
        let make = acts.into_iter().find_map(|act| match act {
            Act::Make(make) => Some(make),
            _ => None,
        });
        (world, make.unwrap())
    };
    let passkey = FakePasskey::new(1);
    let (mut world, make) = begins();
    let number = Digest::from_bytes(make.challenge);
    let now = world.now;
    // One that was made for another number, as of an attempt before.
    let other = Make {
        challenge: [1; 32],
        ..make.clone()
    };
    world.making().made(&number, Ok(passkey.made(&other)), now);
    let says = world.making().says();
    assert!(matches!(
        says,
        MakingStep::Failed {
            why: Unmade::Unfit,
            ..
        }
    ));
    // What comes once it is over changes nothing.
    assert!(
        world
            .making()
            .made(&number, Ok(passkey.made(&make)), now)
            .is_empty()
    );
    for (why, says_so) in [
        (Ungiven::Closed, None),
        (Ungiven::Nothing, Some(Unmade::NoWindow)),
    ] {
        let (mut world, make) = begins();
        let number = Digest::from_bytes(make.challenge);
        let now = world.now;
        world.making().not_given(&number, why, now);
        match (world.making().says(), says_so) {
            (MakingStep::Name { name, .. }, None) => assert_eq!(name.as_deref(), Some(ADA)),
            (MakingStep::Failed { why, .. }, Some(says)) => assert_eq!(why, says),
            (says, _) => panic!("{says:?}"),
        }
    }
}
