// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `system_port.json`: what the system document is told, and what of what it
//! answers counts.

use std::sync::Arc;

use prima::identity::grammar::Home;
use prima::testkit::{Vectors, cases, integer, own_vectors, text};
use prima::{CardId, GateRejection, Secret, b64};
use prism_host::commands::Command;
use prism_host::keys::{CardFace, Presence as _, PresenceError};
use prism_host::lock::{DeviceState, Keys};
use prism_host::outside::{Clock as _, Steady};
use prism_host::sync::State;
use prism_host::system::card::Card;
use prism_host::system::page::{
    Audience, Fact, HomeRow, HomesAct, MAX_ADDRESS_CHARS, MAX_ENTRIES, MAX_HOST_CHARS,
    MAX_KEY_CHARS, MAX_LISTED, MAX_METHOD_CHARS, MAX_NAME_CHARS, MAX_PATH_CHARS, MAX_VALUE_CHARS,
    PASSPHRASE_WORDS, PIN_DIGITS, Page, PairCredential, SecretForm, SecurityAct, SecurityItem,
    SharePerson, ShareSubject, ShareThread, SignInAct, SignInPage, Submit, UnlockWith, UpdatePage,
};
use prism_host::system::port::{Asks, FromSystem, HomeFace, Showing, ToSystem, Why};
use prism_host::system::{Act, DECISION_MS, GUARD_MS, Place, Settle, Surface, TOKEN_BYTES};
use prism_host::teller::Typed;
use prism_host::testkit::{
    FakeClock, FakeDraw, FakeHolder, FakeLockWatch, FakePresence, signed_in, wait_for,
};
use serde_json::{Value as Json, json};
use zeroize::Zeroizing;

use crate::{json as read_json, kind_of, spelled, steps, value};

fn vectors() -> Vectors {
    own_vectors("system_port")
}

fn string(json: &Json) -> String {
    text(json).to_owned()
}

/// Each of a list that may be empty.
fn each<T>(list: &Json, read: impl Fn(&Json) -> T) -> Vec<T> {
    list.as_array().unwrap().iter().map(read).collect()
}

fn fact(json: &Json) -> Fact {
    Fact {
        label: string(&json["label"]),
        value: string(&json["value"]),
        untrusted: json["untrusted"].as_bool().unwrap(),
    }
}

fn state(json: &Json) -> State {
    let all = [
        State::Live,
        State::Lost,
        State::Locked,
        State::Mismatch,
        State::SignedOut,
    ];
    let named = all.into_iter().find(|state| state.name() == text(json));
    named.expect("a home stands so")
}

/// The page the host has, which is written as `json`.
fn page_of(json: &Json) -> Page {
    match text(&json["page"]) {
        "secret" => Page::Secret {
            kinds: spelled(&json["kinds"]),
        },
        "pair" => Page::Pair {
            platforms: each(&json["platforms"], string),
            credentials: each(&json["credentials"], |it| PairCredential {
                entry: spelled(&it["entry"]),
                name: string(&it["name"]),
                platform: string(&it["platform"]),
            }),
        },
        "share" => Page::Share {
            subject: ShareSubject {
                kind: string(&json["subject"]["kind"]),
                reference: string(&json["subject"]["ref"]),
                name: string(&json["subject"]["name"]),
            },
            people: each(&json["people"], |it| SharePerson {
                person: spelled(&it["person"]),
                name: string(&it["name"]),
            }),
            threads: each(&json["threads"], |it| ShareThread {
                thread: spelled(&it["thread"]),
                title: string(&it["title"]),
            }),
        },
        "security" => {
            let items = |name: &str| {
                each(&json[name], |it| SecurityItem {
                    id: string(&it["id"]),
                    name: string(&it["name"]),
                    facts: each(&it["facts"], fact),
                })
            };
            Page::Security {
                devices: items("devices"),
                answers: items("answers"),
                suspended: items("suspended"),
                may_invite: json["may_invite"].as_bool().unwrap(),
            }
        }
        "homes" => Page::Homes {
            homes: each(&json["homes"], |it| HomeRow {
                home: string(&it["home"]),
                name: string(&it["name"]),
                origin: string(&it["origin"]),
                state: state(&it["state"]),
                waiting: spelled(&it["waiting"]),
                shown: it["shown"].as_bool().unwrap(),
            }),
        },
        "unlock" => Page::Unlock {
            with: match text(&json["with"]) {
                "pin" => UnlockWith::Pin,
                "passphrase" => UnlockWith::Passphrase,
                other => panic!("{other}"),
            },
        },
        "update" => {
            let names = |name: &str| each(&json[name], string);
            let newer = string(&json["newer"]);
            Page::Update(match text(&json["step"]) {
                "asks" => UpdatePage::Asks {
                    this: string(&json["this"]),
                    newer,
                    older: names("older"),
                    unknown: names("unknown"),
                    why: json["why"].as_str().map(str::to_owned),
                },
                "fetching" => UpdatePage::Fetching { newer },
                "installing" => UpdatePage::Installing { newer },
                "fetched" => UpdatePage::Fetched {
                    newer,
                    command: string(&json["command"]),
                },
                other => panic!("{other}"),
            })
        }
        "sign_in" => Page::SignIn(match text(&json["step"]) {
            "start" => SignInPage::Start,
            "waiting" => SignInPage::Waiting {
                name: string(&json["name"]),
                code: string(&json["code"]),
            },
            "confirm_account" => SignInPage::ConfirmAccount {
                account: string(&json["account"]),
            },
            "failed" => SignInPage::Failed {
                why: string(&json["why"]),
            },
            other => panic!("{other}"),
        }),
        other => panic!("{other}"),
    }
}

/// What was typed on the page for a credential.
fn typed_json(typed: &Typed) -> (&'static str, Json) {
    let field = |key: &str, value: &Secret<String>| json!({"key": key, "value": value.expose_secret().as_str()});
    match typed {
        Typed::ApiKey(value) => ("api_key", json!([field("value", value)])),
        Typed::Chat(value) => ("chat", json!([field("value", value)])),
        Typed::Signing(value) => ("signing", json!([field("value", value)])),
        Typed::Registry(value) => ("registry", json!([field("value", value)])),
        Typed::Bundle(fields) => {
            let fields = fields.iter().map(|(key, value)| field(key, value));
            ("bundle", fields.collect())
        }
        Typed::OauthClient { client_secret, .. } => (
            "oauth_client",
            json!([field("client_secret", client_secret)]),
        ),
    }
}

fn secret_json(form: &SecretForm) -> Json {
    let (kind, fields) = typed_json(&form.typed);
    let to = serde_json::to_value(&form.destination).unwrap();
    assert_eq!((&to["scheme"], &to["port"]), (&json!("https"), &json!(443)));
    let mut json = json!({"page": "secret", "name": form.name, "kind": kind,
        "hosts": to["hosts"], "paths": to["paths"], "methods": to["methods"],
        "disclosable": form.disclosable, "fields": fields});
    if let Some(placement) = &form.placement {
        json["placement"] = placement.as_str().into();
    }
    if let Some(provider) = &form.provider {
        json["provider"] = provider.as_str().into();
    }
    if let Typed::OauthClient { client, .. } = &form.typed {
        json["client"] = serde_json::to_value(client).unwrap();
    }
    json
}

/// Every member of what `submit` was read of.
fn submit_json(submit: &Submit) -> Json {
    match submit {
        Submit::Update => json!({"page": "update"}),
        Submit::Secret(form) => secret_json(form),
        Submit::Pair {
            platform,
            entry,
            opened_with,
            signed_with,
        } => {
            let mut json = json!({"page": "pair", "platform": platform,
                "entry": entry.to_string()});
            for (name, entry) in [("opened_with", opened_with), ("signed_with", signed_with)] {
                if let Some(entry) = entry {
                    json[name] = entry.to_string().into();
                }
            }
            json
        }
        Submit::Share(audience) => json!({"page": "share", "audience": match audience {
            Audience::Person(person) => json!({"person": person.to_string()}),
            Audience::Thread(thread) => json!({"thread": thread.to_string()}),
            Audience::Everyone => json!({"everyone": {}}),
        }}),
        Submit::Security(act) => json!({"page": "security", "act": match act {
            SecurityAct::SettleDevice { id, verdict } => {
                json!({"settle_device": {"id": id, "verdict": verdict}})
            }
            SecurityAct::Readmit { id } => json!({"readmit": {"id": id}}),
            SecurityAct::Forget { id } => json!({"forget": {"id": id}}),
            SecurityAct::Broaden { id } => json!({"broaden": {"id": id}}),
            SecurityAct::Reenable { id } => json!({"reenable": {"id": id}}),
            SecurityAct::Invite => json!({"invite": {}}),
            SecurityAct::SignOut => json!({"sign_out": {}}),
        }}),
        Submit::Homes(act) => json!({"page": "homes", "act": match act {
            HomesAct::Show { home } => json!({"show": {"home": home.as_str()}}),
            HomesAct::Add { address } => json!({"add": {"address": address}}),
            HomesAct::Rename { home, name } => {
                json!({"rename": {"home": home.as_str(), "name": name}})
            }
            HomesAct::Remove { home } => json!({"remove": {"home": home.as_str()}}),
        }}),
        Submit::Unlock(secret) => {
            json!({"page": "unlock", "secret": secret.expose_secret().as_str()})
        }
        Submit::SignIn(act) => json!({"page": "sign_in", "act": match act {
            SignInAct::Start => json!({"start": {}}),
            SignInAct::Cancel => json!({"cancel": {}}),
            SignInAct::Confirm => json!({"confirm": {}}),
            SignInAct::Recover { code } => {
                json!({"recover": {"code": code.expose_secret().as_str()}})
            }
        }}),
    }
}

/// `submit` with what was typed in the order of its keys, as the host keeps
/// it: the order says nothing.
fn by_key(mut submit: Json) -> Json {
    if let Some(fields) = submit.get_mut("fields").and_then(Json::as_array_mut) {
        fields.sort_by_key(|field| string(&field["key"]));
    }
    submit
}

/// What a case submits, once a text of it is as long as `fill` says.
fn submitted(case: &Json) -> Json {
    let mut submit = case["submit"].clone();
    if let Some(fill) = case.get("fill") {
        let held = submit.pointer_mut(text(&fill["at"])).unwrap();
        let chars = usize::try_from(integer(&fill["chars"])).unwrap();
        let more = chars - text(held).chars().count();
        *held = (string(held) + &fill.get("of").map_or("a", text).repeat(more)).into();
    }
    submit
}

#[test]
fn a_page_takes_its_own_submission_and_no_other() {
    let vectors = vectors();
    let read = [
        "limits",
        "whys",
        "homes",
        "key",
        "pages",
        "responses",
        "unread",
        "exchanges",
        "hidden",
    ];
    vectors.assert_sections(&read, &[]);
    let mut pages = std::collections::BTreeSet::new();
    for group in vectors.cases("pages") {
        let (why, page) = (&group["why"], page_of(&group["page"]));
        assert_eq!(serde_json::to_value(&page).unwrap(), group["page"], "{why}");
        pages.insert(text(&group["page"]["page"]));
        // One that shows how far something is takes nothing.
        for case in group["taken"].as_array().unwrap() {
            let submit = Submit::read(&page, &value(&submitted(case)));
            let taken = submit.map(|submit| submit_json(&submit));
            assert_eq!(taken, Ok(by_key(submitted(case))), "{why}: {case}");
        }
        for case in cases(&group["refused"]) {
            let refused = Submit::read(&page, &value(&submitted(case))).err();
            let field = refused.map(|unfit| unfit.0);
            assert_eq!(field, case["field"].as_str(), "{why}: {case}");
        }
    }
    assert_eq!(pages.len(), 8, "every page there is");
}

#[test]
fn a_host_counts_as_the_vector_says() {
    let vectors = vectors();
    let limits = vectors.section("limits");
    let counts = json!({
        "guard_ms": GUARD_MS,
        "decision_ms": DECISION_MS,
        "token_bytes": TOKEN_BYTES,
        "name_chars": MAX_NAME_CHARS,
        "address_chars": MAX_ADDRESS_CHARS,
        "entries": MAX_ENTRIES,
        "host_chars": MAX_HOST_CHARS,
        "path_chars": MAX_PATH_CHARS,
        "method_chars": MAX_METHOD_CHARS,
        "key_chars": MAX_KEY_CHARS,
        "value_chars": MAX_VALUE_CHARS,
        "pin_digits": PIN_DIGITS,
        "passphrase_words": PASSPHRASE_WORDS,
        "listed": MAX_LISTED,
    });
    assert_eq!(*limits, counts);
    let listed = |count| Page::Secret {
        kinds: vec![prima::teller::CredentialKind::ApiKey; count],
    };
    assert!(listed(MAX_LISTED).is_bounded() && !listed(MAX_LISTED + 1).is_bounded());

    let whys = [
        Why::Answered,
        Why::SettledElsewhere,
        Why::Withdrawn,
        Why::Expired,
        Why::Revoked,
        Why::Replaced,
    ];
    let whys = serde_json::to_value(whys).unwrap();
    assert_eq!(whys, *vectors.section("whys"));
}

fn read(message: String) -> Result<FromSystem, prism_host::Unfit> {
    FromSystem::read(Zeroizing::new(message))
}

/// The command a response comes by, by its name.
fn command(name: &str) -> Command {
    let mut all = Command::ALL.into_iter();
    all.find(|command| command.name() == name).expect(name)
}

#[test]
fn a_response_is_one_of_four_or_is_none() {
    let vectors = vectors();
    for case in vectors.cases("responses") {
        let said = read(string(&case["text"])).unwrap();
        // It prints as the command it comes by, and as nothing else.
        assert_eq!(format!("{said:?}"), case["command"], "{}", case["why"]);
    }
    for case in vectors.cases("unread") {
        let field = read(string(&case["text"])).err().map(|unfit| unfit.0);
        assert_eq!(field, case["field"].as_str(), "{}", case["why"]);
    }
}

/// What nobody may read in a log is in nothing the host prints.
#[test]
fn what_was_typed_and_a_token_are_never_printed() {
    const TOKEN: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
    for case in vectors().cases("hidden") {
        let page = page_of(&case["page"]);
        let message = json!({"t": "submit", "token": TOKEN, "submit": case["submit"]});
        let said = read(message.to_string()).unwrap();
        let FromSystem::Submit { submit, .. } = &said else {
            panic!("{said:?}");
        };
        let came = Submit::read(&page, submit);
        let showing = Showing {
            token: TOKEN.to_owned(),
            seq: 1,
            home: None,
        };
        let mut desk = Desk::new(&vectors());
        let acts = desk.surface.queue_page(None, page.clone(), desk.now()).1;
        desk.done(acts);
        desk.passes(GUARD_MS);
        let mut message = message;
        message["token"] = desk.tokens[0].as_str().into();
        let acts = desk.respond(Command::SystemSubmit, &message);
        let told = ToSystem::Page { showing, page };
        let printed = format!("{said:?} {said:#?} {came:?} {told:?} {told:#?} {acts:?} {acts:#?}");
        for token in [TOKEN, desk.tokens[0].as_str()] {
            assert!(!printed.contains(token), "{}: {printed}", case["why"]);
        }
        // What the document is told of it says no more.
        let told: String = acts
            .iter()
            .filter_map(|act| match act {
                Act::Tell(told) => Some(told.write()),
                _ => None,
            })
            .collect();
        for typed in cases(&case["typed"]) {
            let typed = text(typed);
            assert!(text(&json!(case["submit"].to_string())).contains(typed));
            assert!(!printed.contains(typed), "{}: {printed}", case["why"]);
            assert!(!told.contains(typed), "{}: {told}", case["why"]);
        }
        assert_eq!(acts.len(), 1, "it was read, or it was said why not");
    }
}

/// A surface whose document listens as soon as there is one, with a device
/// and its person.
struct Desk {
    homes: Vec<HomeFace>,
    surface: Surface,
    clock: Arc<FakeClock>,
    watch: Arc<FakeLockWatch>,
    presence: FakePresence,
    keys: Keys,
    instance: u64,
    /// The token of each presentation, in their order, and the last `seq`.
    tokens: Vec<String>,
    seq: u64,
    /// The last page or question.
    number: u64,
    /// The last card that was to be settled, and the last prompt.
    settling: Option<CardId>,
    prompt: Option<CardFace>,
}

impl Desk {
    fn new(vectors: &Vectors) -> Self {
        let clock = Arc::new(FakeClock::at(1_000));
        let watch = Arc::new(FakeLockWatch::unlocked());
        let key = vectors.section("key");
        let seed = b64::decode_url(text(&key["seed"])).unwrap();
        let holder = FakeHolder::new(seed.try_into().unwrap(), watch.clone());
        let holder = Arc::new(holder);
        assert_eq!(holder.key().kid().to_string(), text(&key["kid"]));
        let homes = vectors.cases("homes").iter().map(|it| HomeFace {
            name: string(&it["name"]),
            origin: string(&it["origin"]),
            account: string(&it["account"]),
        });
        Self {
            homes: homes.collect(),
            surface: Surface::new(Arc::new(FakeDraw::default())),
            presence: FakePresence::new(clock.clone()),
            keys: signed_in(&holder, &watch),
            clock,
            watch,
            instance: 0,
            tokens: Vec::new(),
            seq: 0,
            number: 0,
            settling: None,
            prompt: None,
        }
    }

    fn now(&self) -> Steady {
        self.clock.now().steady
    }

    fn place(&self, origin: &Json) -> Place {
        let face = self.homes.iter().find(|face| face.origin == text(origin));
        Place {
            home: Home::parse(text(origin)).unwrap(),
            epoch: 1,
            face: face.unwrap().clone(),
        }
    }

    /// What the document is told, with each token by the number of its
    /// presentation. A new one is another's, and later.
    fn told(&mut self, told: &ToSystem) -> Json {
        let mut told = read_json(&told.write());
        if let Some(showing) = told.get_mut("showing") {
            let showing = showing.as_object_mut().unwrap();
            let seq = integer(&showing.remove("seq").unwrap());
            assert!(seq > self.seq);
            self.seq = seq;
            let token = string(&showing["token"]);
            let bytes = usize::try_from(integer(&vectors().section("limits")["token_bytes"]));
            assert_eq!(b64::decode_url(&token).unwrap().len(), bytes.unwrap());
            assert!(!self.tokens.contains(&token));
            self.tokens.push(token);
        }
        let at = if told.get("showing").is_some() {
            "/showing/token"
        } else {
            "/token"
        };
        let token = told.pointer_mut(at).unwrap();
        let nth = self.tokens.iter().position(|it| it == text(token)).unwrap();
        *token = format!("${}", nth + 1).into();
        told
    }

    /// What `acts` are, as the vectors have them. The surface itself comes
    /// and goes unsaid.
    fn done(&mut self, acts: Vec<Act>) -> Vec<Json> {
        let mut gave = Vec::new();
        let mut windows = Vec::new();
        for act in acts {
            gave.push(match act {
                Act::Create(_) | Act::Destroy(_) => {
                    windows.push(act);
                    continue;
                }
                Act::Open(_) => continue,
                Act::Tell(told) => json!({"tell": self.told(&told)}),
                Act::Settle(settle) => {
                    self.settling = Some(settle.card);
                    json!({"settle": settle_json(&settle)})
                }
                Act::Prompt(face) => {
                    let title = face.title.clone();
                    self.prompt = Some(face);
                    json!({"prompt": title})
                }
                Act::EndPrompt(_) => json!({"end_prompt": true}),
                Act::Submitted { submit, .. } => json!({"submit": submit_json(&submit)}),
                Act::Answered { yes, .. } => json!({"answer": yes}),
                Act::Closed { .. } => json!({"unanswered": true}),
                Act::Unmade => panic!("the surface is made"),
            });
        }
        for window in windows {
            let now = self.now();
            let acts = match window {
                Act::Create(instance) => {
                    self.instance = instance;
                    self.surface.listen(instance, now)
                }
                Act::Destroy(instance) => self.surface.gone(instance, now),
                other => panic!("{other:?}"),
            };
            gave.extend(self.done(acts));
        }
        gave
    }

    fn passes(&mut self, ms: u64) -> Vec<Json> {
        self.clock.pass(ms);
        let acts = self.surface.tick(self.now());
        self.done(acts)
    }

    fn respond(&mut self, command: Command, message: &Json) -> Vec<Act> {
        let text = Zeroizing::new(message.to_string());
        let now = self.now();
        self.surface.respond(self.instance, command, text, now)
    }

    /// What comes of what the document says in `step`.
    fn says(&mut self, step: &Json) -> Vec<Act> {
        let mut message = step["says"].clone();
        if let Some(nth) = text(&message["token"]).strip_prefix('$') {
            let nth: usize = nth.parse().unwrap();
            message["token"] = self.tokens[nth - 1].as_str().into();
        }
        let by = match step.get("command") {
            Some(name) => string(name),
            None => format!("system_{}", text(&message["t"])),
        };
        if step.get("document").is_none() {
            return self.respond(command(&by), &message);
        }
        self.instance += 1;
        let acts = self.respond(command(&by), &message);
        self.instance -= 1;
        acts
    }

    /// The person's answer to the last prompt there was.
    fn decided(&mut self, presence: &Json) -> Vec<Act> {
        let failure = match text(presence) {
            "given" => None,
            "cancelled" => Some(PresenceError::Cancelled),
            "failed" => Some(PresenceError::Failed),
            "locked_out" => Some(PresenceError::LockedOut),
            "unavailable" => Some(PresenceError::Unavailable),
            other => panic!("{other}"),
        };
        if let Some(failure) = failure {
            self.presence.fails(failure);
        }
        let face = self.prompt.as_ref().expect("a prompt was out");
        let came = wait_for(self.presence.confirm(face));
        let (decision, now) = (face.decision, self.now());
        self.surface.decided(decision, came, &self.keys, now)
    }

    fn happens(&mut self, step: &'static Json) -> Vec<Act> {
        const HAPPENS: [&str; 12] = [
            "card",
            "page",
            "ask",
            "passes_ms",
            "disturbed",
            "says",
            "settled",
            "finished",
            "presence",
            "locks",
            "over",
            "withdrawn",
        ];
        let now = self.now();
        match kind_of(step, &HAPPENS) {
            ("card", card) => {
                let card = Card::read(&value(card)).unwrap();
                self.surface.card(self.place(&step["home"]), card, now)
            }
            ("page", page) => {
                let (number, acts) = self.surface.queue_page(None, page_of(page), now);
                self.number = number;
                acts
            }
            ("ask", asks) => {
                let asks = match text(asks) {
                    "open_link" => Asks::OpenLink,
                    "download" => Asks::Download,
                    other => panic!("{other}"),
                };
                let (place, facts) = (self.place(&step["home"]), each(&step["facts"], fact));
                let (number, acts) = self.surface.ask(place, asks, facts, now).unwrap();
                self.number = number;
                acts
            }
            ("passes_ms", ms) => {
                self.clock.pass(integer(ms));
                self.surface.tick(self.now())
            }
            ("disturbed", _) => {
                self.surface.disturbed(now);
                Vec::new()
            }
            ("says", _) => self.says(step),
            ("settled", with) => {
                let card = self.settling.expect("a card was to be settled");
                self.surface.settled(card, came(with), now)
            }
            ("finished", with) => self.surface.finish(self.number, came(with), now),
            ("presence", presence) => self.decided(presence),
            ("locks", _) => {
                self.watch.enter(DeviceState::Locked);
                assert!(!self.keys.changed(DeviceState::Locked));
                self.surface.locked(now)
            }
            ("over", home) => {
                let home = Home::parse(text(home)).unwrap();
                self.surface.over(&home, now)
            }
            (_, _) => self.surface.withdraw(self.number, now),
        }
    }
}

/// What a settlement or a page's submission came to: `{}`, or a refusal.
fn came(with: &Json) -> Result<(), GateRejection> {
    let is_done = with.as_object().unwrap().is_empty();
    if is_done { Ok(()) } else { Err(spelled(with)) }
}

fn settle_json(settle: &Settle) -> Json {
    assert_eq!(settle.epoch, 1);
    let mut json = json!({"home": settle.home.as_str(), "card": settle.card.to_string(),
        "revision": settle.revision, "verdict": settle.verdict});
    if let Some(signed) = &settle.signed {
        json["signed"] = signed.as_str().into();
    }
    json
}

/// Takes the host's own words out of a refusal the vectors say by its class
/// and its reason alone.
fn reworded(gave: &mut Json, says: &Json) {
    let own = says.pointer("/tell/refusal").and_then(Json::as_object);
    if own.is_some_and(|refusal| refusal.len() == 2)
        && let Some(refusal) = gave.pointer_mut("/tell/refusal")
    {
        let refusal = refusal.as_object_mut().unwrap();
        assert!(!text(&refusal.remove("message").unwrap()).is_empty());
        assert_eq!(refusal.remove("stage").unwrap(), "surface");
    }
}

#[test]
fn a_presentation_is_answered_once_by_its_person() {
    let vectors = vectors();
    let mut signed = 0;
    for exchange in vectors.cases("exchanges") {
        let mut desk = Desk::new(&vectors);
        for (why, step) in steps(exchange) {
            let acts = desk.happens(step);
            let mut gave = desk.done(acts);
            let gives = step["gives"].as_array().unwrap();
            for (gave, says) in gave.iter_mut().zip(gives) {
                reworded(gave, says);
            }
            assert_eq!(gave, *gives, "{why}");
            signed += gave
                .iter()
                .filter(|it| it.pointer("/settle/signed").is_some())
                .count();
        }
    }
    assert_eq!(signed, 1, "a presence signs, and nothing else does");
}
