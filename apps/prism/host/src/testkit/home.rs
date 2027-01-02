// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's end of a device's channel, by the codecs a home reads and
//! writes it with. It holds a device to its key, as a home does.

use std::collections::{BTreeMap, VecDeque};
use std::num::NonZeroU16;

use ed25519_dalek::{Signer as _, SigningKey};
use prima::Class;
use prima::device::came::{Came, READS};
use prima::device::cert::Terms;
use prima::device::hello;
use prima::device::login::Unnamed;
use prima::device::proof::{Binding, Challenge, Purpose};
use prima::device::unlock::{LOCK, Ticket, UNLOCK, Unlock, challenged, read_lock};
use prima::device::whose::{Answer, HomeKey, Question, Statement};
use prima::device::wire::{FromDevice, FromHome, Intent, Standing, Ways};
use prima::device::{Id, Signer};
use prima::digest::{Digest, decode_hex};
use prima::identity::grammar::{Address, Home};
use prima::identity::sign_in::{self, Request};
use prima::identity::{Identifier, Verifier as _};
use prima::json::{self, Value, object};
use prima::link::{PeerKey, PlainLink};

use crate::by_link::home_of;
use crate::channel::Known;
use crate::curves::Curves;
use crate::keys::PublicKey;
use crate::outside::Now;
use crate::realm::{Act, Homes};
use crate::transport::{Line, Net, Unmet};
use crate::whose::{Met, Shown};
use crate::wire::Text;

/// What the home's clock says, whatever anybody else's does.
const NOW: u64 = 1_000;

/// How long a certificate lasts.
pub const CERTIFICATE_MS: u64 = 3_600_000;

/// What a home says where its person signed too late.
pub const TOO_LATE: &str = "That took too long. Confirm with your passkey once more.";

/// What a home does with a device that says hello.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Lets {
    In,
    Wait,
    Nobody,
    /// It cannot now, and says so.
    Later,
    /// It does, and its word of that is lost.
    Unheard,
}

pub struct FakeHome {
    home: Home,
    /// The home that its device knows it as, where that is another address of
    /// its.
    called: Option<Home>,
    /// The address it takes itself to be at, by what stands before it.
    pub goes_by: Home,
    /// The device's key, by which it says hello.
    key: PublicKey,
    /// The keys it had before. Its account lists them still, and the home
    /// lets each in that says it is there.
    before: Vec<PublicKey>,
    installation: SigningKey,
    /// The key it is known by, and the one that answers for it now.
    lasting: SigningKey,
    answering: SigningKey,
    /// The tunnel key the device comes by, where it comes by the home's link.
    pub peer: Option<PeerKey>,
    /// How far it reads.
    pub reads: u64,
    pub lets: Lets,
    /// What it tells of its ways to a device that stands.
    pub tells: Option<Ways>,
    /// Whether its socket opens and nothing comes over it.
    pub is_dead: bool,
    /// Whether it lists a tunnel key as the device's that is said to it.
    pub lists: bool,
    /// Whether whoever has it answer says what became of a ticket.
    pub is_slow: bool,
    /// Whether it says nothing of what its device's person signs.
    pub is_mute: bool,
    /// What the device called itself last.
    pub device_name: String,
    account: Option<Identifier>,
    /// Whether the last hello brought what lets a new person in, and whether
    /// somebody came in by that: it is good once.
    is_brought: bool,
    is_spent: bool,
    drawn: u8,
    asked: Option<Request>,
    /// What the device's person signs to let it in, which was asked last.
    pub confirms: Option<Request>,
    renewing: Option<Challenge>,
    unlocking: Option<Challenge>,
    ticket: Option<Ticket>,
    /// The sessions the device unlocked and has not locked.
    pub open: Vec<Id>,
    /// What each hello brought, and each other word by its type.
    pub heard: Vec<String>,
    /// The directory its page names, or none where nobody answers there.
    pub names: Option<Result<Address, Unnamed>>,
    /// Whether nobody is met there, and why, where the network knows that.
    pub is_away: bool,
    pub unmet: Option<Unmet>,
    /// All that was said to it, as it came.
    pub texts: Vec<String>,
}

struct Installation<'a>(&'a SigningKey);

impl Signer for Installation<'_> {
    fn sign(&self, message: &[u8]) -> [u8; 64] {
        self.0.sign(message).to_bytes()
    }
}

fn id(text: &str) -> Id {
    Id::parse(text).expect("an id")
}

/// The key that the home at `home` is known by, where that is an address.
fn lasting(home: &Home) -> SigningKey {
    seeded(home.as_str())
}

fn seeded(by: &str) -> SigningKey {
    let seed = decode_hex(&Digest::of(by.as_bytes()).hex());
    SigningKey::from_bytes(&seed.expect("a digest is 32 bytes"))
}

/// By it a home knows the device's tunnel key, where it comes by a link.
pub fn peer() -> PeerKey {
    PeerKey::parse(&"5e".repeat(32)).expect("a tunnel key")
}

/// A home makes what it calls a device of that device's key.
fn client_of(key: &PublicKey) -> Id {
    id(&format!("pcl_{}", key.kid().hex()))
}

impl FakeHome {
    /// The home at `home`, for the device of `key`.
    pub fn new(home: Home, key: PublicKey) -> Self {
        let lasting = lasting(&home);
        Self::of(home, lasting, None, key)
    }

    /// The home of `name`, which is reached on `port` by a link alone, and that
    /// link.
    pub fn by_link(name: &str, port: u16, key: PublicKey) -> (Self, PlainLink) {
        let lasting = seeded(name);
        let home_key = HomeKey::of(lasting.verifying_key().to_bytes());
        let port = NonZeroU16::new(port).expect("a port");
        let link = PlainLink::of(port, "tcAbc", home_key).expect("a link");
        let home = Self::of(home_of(&link), lasting, Some(peer()), key);
        (home, link)
    }

    fn of(home: Home, lasting: SigningKey, peer: Option<PeerKey>, key: PublicKey) -> Self {
        Self {
            goes_by: home.clone(),
            home,
            called: None,
            lasting,
            answering: SigningKey::from_bytes(&[8; 32]),
            peer,
            reads: READS,
            key,
            before: Vec::new(),
            installation: SigningKey::from_bytes(&[9; 32]),
            lets: Lets::In,
            tells: None,
            is_dead: false,
            lists: true,
            is_slow: false,
            is_mute: false,
            device_name: String::new(),
            account: None,
            is_brought: false,
            is_spent: false,
            drawn: 0,
            asked: None,
            confirms: None,
            renewing: None,
            unlocking: None,
            ticket: None,
            open: Vec::new(),
            heard: Vec::new(),
            names: Some(Ok(super::directory())),
            is_away: false,
            unmet: None,
            texts: Vec::new(),
        }
    }

    /// The same home at another address of its.
    pub fn also_at(&self, home: Home) -> Self {
        let lasting = self.lasting.clone();
        Self::of(home, lasting, None, self.key)
    }

    /// The same home by its link, and that link.
    pub fn also_by_link(&self, address: &str) -> (Self, PlainLink) {
        let port = NonZeroU16::new(4_000).expect("a port");
        let link = PlainLink::of(port, address, self.home_key()).expect("a link");
        let home = Self::of(home_of(&link), self.lasting.clone(), Some(peer()), self.key);
        (home, link)
    }

    /// Where it is.
    pub const fn home(&self) -> &Home {
        &self.home
    }

    /// The key that the home is known by.
    pub fn home_key(&self) -> HomeKey {
        HomeKey::of(self.lasting.verifying_key().to_bytes())
    }

    /// What a host has of it that it let in.
    pub fn known(&self) -> Known {
        Known {
            key: self.home_key(),
            client: Some(self.client()),
        }
    }

    /// What the home answers whoever asks whose it is, by `now`.
    pub fn shows(&self, question: &Question, now: u64) -> Answer {
        let key = self.answering.verifying_key().to_bytes();
        let lasting = Installation(&self.lasting);
        let statement = Statement::make(key, now + 1_000, &lasting);
        question.answer(statement, self.reads, &Installation(&self.answering))
    }

    /// How the device comes to it.
    fn came(&self) -> Came {
        Came::to(&self.home, self.peer, READS).expect("it came")
    }

    /// What comes with a socket that opens, where the host knows no key yet.
    pub fn met(&self, now: u64) -> Met {
        let question = Question::new(self.home.clone(), self.peer, drawn(), READS);
        let question = question.expect("a question");
        let answer = self.shows(&question, now);
        Met {
            came: self.came(),
            shown: Some(Shown {
                question,
                answer,
                at: now,
            }),
        }
    }

    /// What the home calls the device.
    pub fn client(&self) -> Id {
        client_of(&self.key)
    }

    /// The device has another key from here on, which its account lists too.
    pub fn meets(&mut self, key: PublicKey) {
        let before = std::mem::replace(&mut self.key, key);
        self.before.push(before);
    }

    fn draws(&mut self) -> [u8; 32] {
        self.drawn += 1;
        drawn()
    }

    fn binding(&self) -> Binding {
        self.binding_of(self.key)
    }

    fn binding_of(&self, key: PublicKey) -> Binding {
        Binding {
            home: self.goes_by.clone(),
            athanor: id("ath_1"),
            client_id: client_of(&key),
            device_key: key.0,
        }
    }

    fn standing(&self) -> Standing {
        Standing {
            client_id: self.client(),
            athanor: id("ath_1"),
            expires_at: NOW + CERTIFICATE_MS,
        }
    }

    fn certificate(&self) -> Box<prima::device::cert::Certificate> {
        let terms = Terms {
            kid: self.key.kid(),
            client_id: self.client(),
            identifier: self.account.unwrap_or_else(|| {
                let genesis = Digest::of(b"an account").hex();
                Identifier::parse(&format!("per_{genesis}")).expect("an account")
            }),
            head: Digest::of(b"head"),
            athanor: id("ath_1"),
            audience: self.home.clone(),
            not_before: NOW,
            expires_at: NOW + CERTIFICATE_MS,
        };
        Box::new(
            terms
                .issue(&Installation(&self.installation))
                .expect("terms"),
        )
    }

    /// The word that lets the device in.
    pub fn admits(&self) -> String {
        written(&FromHome::Admitted {
            client_id: self.client(),
            certificate: self.certificate(),
            standing: self.standing(),
            home_key: self.home_key(),
        })
    }

    /// Everything the home says to what the device said `now`.
    pub fn hears(&mut self, text: &str, now: u64) -> Vec<String> {
        self.texts.push(text.to_owned());
        if self.is_dead {
            return Vec::new();
        }
        let message = json::read(text.as_bytes()).expect("a device says JSON");
        let message = FromDevice::read(&message).expect("a device's message");
        self.heard.push(message.kind().to_owned());
        let said = match message {
            FromDevice::Hello(hello) => {
                assert_eq!(hello.kid, self.key.kid());
                self.is_brought = hello.admission.is_some();
                if let Some(admission) = &hello.admission {
                    self.heard.push(format!("{admission:?}"));
                }
                (self.account, self.device_name) = (Some(hello.identifier), hello.display_name);
                let return_to = Address::parse(&format!("{}/login", self.goes_by.as_str()));
                let request = Request {
                    audience: self.goes_by.clone(),
                    challenge: self.draws(),
                    expires_at: NOW + 1,
                    return_to: Some(return_to.expect("an address")),
                    purpose: sign_in::Purpose::SignIn,
                };
                self.asked = Some(request.clone());
                vec![FromHome::SignInRequest(Box::new(request))]
            }
            FromDevice::SignInAnswer(answer) => {
                let request = self.asked.take().expect("it was asked");
                let message = hello::signing_bytes(&request, &self.came());
                let signed = Curves.ed25519(&self.key.0, message.as_bytes(), &answer.signature);
                assert!(signed && answer.challenge == request.challenge);
                let refuses = |class, message: &str| {
                    let message = message.to_owned();
                    vec![FromHome::Refused { class, message }]
                };
                match self.lets {
                    Lets::In | Lets::Unheard if self.is_brought && self.is_spent => {
                        refuses(Class::Forbidden, "This link was used.")
                    }
                    Lets::In | Lets::Unheard => {
                        self.is_spent |= self.is_brought;
                        let is_heard = self.lets == Lets::In;
                        let told = self.tells.clone().map(FromHome::Ways);
                        let told = told.iter().map(written);
                        let said = [self.admits()].into_iter().chain(told);
                        return said.filter(|_| is_heard).collect();
                    }
                    Lets::Wait => vec![FromHome::Waits(
                        "Confirm with your passkey, on this device, to let it in.".to_owned(),
                    )],
                    Lets::Nobody => refuses(Class::Forbidden, "This CYFR lets nobody in."),
                    Lets::Later => vec![self.cannot_now()],
                }
            }
            FromDevice::Renew { .. } if self.lets == Lets::Later => vec![self.cannot_now()],
            FromDevice::Renew { client_id, .. } => {
                // It asks for the key that the name is of, whoever says it.
                let is_its = |key: &&PublicKey| client_of(key) == client_id;
                let key = *[self.key]
                    .iter()
                    .chain(&self.before)
                    .find(is_its)
                    .expect("a device that is let in");
                let binding = self.binding_of(key);
                let nonce = self.draws();
                let challenge = Challenge::issue(binding, Purpose::Renew(self.came()), nonce, NOW);
                self.renewing = Some(challenge.clone());
                vec![FromHome::Challenge(Box::new(challenge))]
            }
            FromDevice::Proof(proof) => {
                let held = self.renewing.take();
                assert_eq!(proof.verify(held.as_ref(), NOW, &Curves), Ok(()));
                let stands = [
                    FromHome::Certificate(self.certificate()),
                    FromHome::Standing(self.standing()),
                ];
                let told = self.tells.clone().map(FromHome::Ways);
                stands.into_iter().chain(told).collect()
            }
            FromDevice::Intent(intent) => {
                let id = intent.id.clone();
                let outcome = Ok(self.called(&intent));
                vec![FromHome::Answer { id, outcome }]
            }
            FromDevice::LetIn | FromDevice::LetInAnswer(_) if self.is_mute => Vec::new(),
            FromDevice::LetIn => {
                let request = Request {
                    audience: self.goes_by.clone(),
                    challenge: self.draws(),
                    expires_at: now + sign_in::LIFETIME_MS,
                    return_to: None,
                    purpose: sign_in::Purpose::LetIn {
                        kid: self.key.kid(),
                        removed: false,
                    },
                };
                self.confirms = Some(request.clone());
                vec![FromHome::LetInRequest(Box::new(request))]
            }
            FromDevice::LetInAnswer(answer) => {
                let asked = self.confirms.take().map(|it| it.challenge);
                if asked == Some(answer.challenge) {
                    return vec![self.admits()];
                }
                vec![FromHome::Refused {
                    class: Class::Stale,
                    message: TOO_LATE.to_owned(),
                }]
            }
            FromDevice::Tunnel(own) => {
                self.heard.push(own.hex());
                vec![FromHome::Listed(self.lists)]
            }
            FromDevice::HasWays(at) => {
                self.heard.push(at.to_string());
                Vec::new()
            }
            FromDevice::Connect { .. } | FromDevice::Capabilities(_) => {
                panic!("this host says none of it")
            }
        };
        said.iter().map(written).collect()
    }

    /// Its word for a device that it lets in another time.
    fn cannot_now(&self) -> FromHome {
        FromHome::Refused {
            class: Class::Unavailable,
            message: "Your account could not be read just now.".to_owned(),
        }
    }

    fn called(&mut self, intent: &Intent) -> Value {
        let args = Value::Object(intent.args.clone());
        self.heard.push(intent.operation.to_string());
        match intent.operation.as_str() {
            UNLOCK => match Unlock::read(&args).expect("arguments") {
                Unlock::Begin => {
                    let nonce = self.draws();
                    let session = id(&format!("ses_{}", self.drawn));
                    let purpose = Purpose::Unlock { session };
                    let challenge = Challenge::issue(self.binding(), purpose, nonce, NOW);
                    self.unlocking = Some(challenge.clone());
                    challenged(&challenge)
                }
                Unlock::Prove(proof) => {
                    let held = self.unlocking.take();
                    assert_eq!(proof.verify(held.as_ref(), NOW, &Curves), Ok(()));
                    let session = held.and_then(|it| it.session().cloned());
                    let drawn = self.draws();
                    let session = session.expect("an unlock names its session");
                    let (ticket, said) = Ticket::issue(drawn, session, NOW);
                    self.ticket = Some(ticket);
                    object([("ticketed", said)])
                }
            },
            LOCK => {
                let proof = read_lock(&args).expect("a proof");
                let session = proof.challenge().session().expect("a session").clone();
                let held = Challenge::lock(self.binding(), session.clone());
                assert_eq!(proof.verify(Some(&held), NOW, &Curves), Ok(()));
                self.open.retain(|it| *it != session);
                object([("locked", object([]))])
            }
            other => panic!("{other}"),
        }
    }

    /// A ticket for a session, as whoever proved the key is given one.
    pub fn ticketed(&mut self) -> String {
        let drawn = self.draws();
        let session = id(&format!("ses_{}", self.drawn));
        let (ticket, _) = Ticket::issue(drawn, session, NOW);
        self.ticket = Some(ticket);
        prima::b64::encode_url(&drawn)
    }

    /// Whether `ticket` begins a session.
    pub fn redeems(&mut self, ticket: &str) -> bool {
        let digest = Ticket::digest_of(ticket);
        let (Some(held), Some(digest)) = (self.ticket.take(), digest) else {
            return false;
        };
        let session = held.redeem(&digest, NOW).cloned();
        self.open.extend(session.clone());
        session.is_ok()
    }
}

fn written(message: &FromHome) -> String {
    json::write(&message.to_json())
}

/// The home that the device knows as `name`, where it went to last.
pub fn door_of<'a>(
    doors: &'a mut BTreeMap<String, FakeHome>,
    name: &Home,
) -> Option<&'a mut FakeHome> {
    let called = doors
        .iter()
        .find(|(_, it)| it.called.as_ref() == Some(name));
    let at = called.map_or_else(|| name.as_str().to_owned(), |(at, _)| at.clone());
    doors.get_mut(&at)
}

/// Has the homes answer what `homes` says over the channel of its device, and
/// answers what else there is to do, in order. Each home is by its origin.
pub fn at_the_doors(
    homes: &mut Homes,
    doors: &mut BTreeMap<String, FakeHome>,
    acts: Vec<Act>,
    now: Now,
) -> Vec<Act> {
    let (mut next, mut left) = (VecDeque::from(acts), Vec::new());
    while let Some(act) = next.pop_front() {
        let Act::Net { home, net } = act else {
            left.push(act);
            continue;
        };
        if let Net::Through(route) = &net {
            for door in doors.values_mut() {
                door.called.take_if(|it| *it == home);
            }
            let at = doors.get_mut(route.home().as_str());
            at.expect("a home there is").called = Some(home.clone());
        }
        let door = door_of(doors, &home).expect("a home there is");
        next.extend(match &net {
            Net::Look | Net::Dial(_) if door.is_away => {
                let socket = match &net {
                    Net::Dial(socket) => Some(*socket),
                    _ => None,
                };
                match (door.unmet, socket) {
                    (Some(why), _) => homes.unmet(&home, socket, why, now),
                    (None, Some(socket)) => homes.closed(&home, socket, None, now),
                    (None, None) => homes.looked(&home, None, now),
                }
            }
            Net::Look => homes.looked(&home, door.names.clone(), now),
            &Net::Dial(socket) if socket.line == Line::Device => {
                homes.opened(&home, socket, door.met(now.wall), now)
            }
            // What came with the channel is held to it by the host itself.
            Net::Knows(key) => {
                assert_eq!(*key, door.home_key(), "{home:?}");
                left.push(Act::Net { home, net });
                continue;
            }
            Net::Send(socket, Text(text)) if socket.line == Line::Device => {
                let said = door.hears(text, now.wall).into_iter();
                said.flat_map(|it| homes.text(&home, *socket, &it, now))
                    .collect()
            }
            Net::Redeem {
                number,
                ticket: Text(ticket),
            } if !door.is_slow => {
                let came = door.redeems(ticket);
                homes.redeemed(&home, *number, came, now)
            }
            _ => {
                left.push(Act::Net { home, net });
                continue;
            }
        });
    }
    left
}

/// What a home draws, as it does: nobody knows it before, and none comes twice.
pub(crate) fn drawn() -> [u8; 32] {
    let mut bytes = [0; 32];
    getrandom::fill(&mut bytes).expect("the system draws random bytes");
    bytes
}
