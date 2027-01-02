// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `system_port.json`: what the system document is told, and what of what it
//! answers counts.

use std::sync::Arc;

use prima::identity::grammar::Home;
use prima::testkit::{Vectors, cases, integer, own_vectors, text};
use prima::{CardId, GateRejection, b64};
use prism_host::Raw;
use prism_host::Text;
use prism_host::commands::Command;
use prism_host::keys::{CardFace, Presence as _, PresenceError};
use prism_host::lock::{DeviceState, Keys};
use prism_host::outside::{Clock as _, Steady};
use prism_host::passkeys::ROOM_PX;
use prism_host::sync::State;
use prism_host::system::card::{AnsweredOn, Card, On, Verdict};
use prism_host::system::form::{self, Came, Done, Form, MAX_FORM_CALLS};
use prism_host::system::page::{
    Computer, Fact, Going, HomeRow, HomesAct, Leaving, Left, LetsIn, MAX_ADDRESS_CHARS, MAX_LISTED,
    MAX_NAME_CHARS, MakingAct, MakingPage, MakingStep, Note, Notice, Over, Page, Passkey, Reserved,
    Seen, SignInAct, SignInPage, Signs, Submit, TermsFace, Trouble, Unfinished, Unmade, UpdatePage,
};
use prism_host::system::port::{AccountFace, Asks, FromSystem, HomeFace, Showing, ToSystem, Why};
use prism_host::system::{Act, Asked, GUARD_MS, Place, Settle, Surface, TOKEN_BYTES, Waits};
use prism_host::testkit::{
    FakeClock, FakeDraw, FakeHolder, FakeLockWatch, FakePresence, signed_in, wait_for,
};
use serde_json::{Value as Json, json};
use zeroize::Zeroizing;

use crate::{json as read_json, kind_of, spelled, steps, value};

/// Every reason a presentation closes for.
const WHYS: [Why; 6] = [
    Why::Answered,
    Why::SettledElsewhere,
    Why::Withdrawn,
    Why::Expired,
    Why::Revoked,
    Why::Replaced,
];

fn vectors() -> Vectors {
    own_vectors("system_port")
}

fn string(json: &Json) -> String {
    text(json).to_owned()
}

fn account(json: &Json) -> AccountFace {
    AccountFace {
        id: string(&json["id"]),
        name: json.get("name").map(string),
    }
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
        State::KeyLocked,
        State::Mismatch,
        State::SignedOut,
    ];
    let named = all.into_iter().find(|state| state.name() == text(json));
    named.expect("a home stands so")
}

/// What there is to say of a home, which is written as `json`.
fn passkey(json: &Json) -> Passkey {
    let (name, of) = json.as_object().unwrap().iter().next().unwrap();
    match name.as_str() {
        "opened" => Passkey::Opened {
            instead: of.get("instead").is_some(),
        },
        "pressed" => Passkey::Pressed {},
        "signed" => Passkey::Signed {
            held_up: of.get("held_up").is_some(),
        },
        "no_browser" => Passkey::NoBrowser {},
        "clock" => Passkey::Clock {},
        "over" => Passkey::Over {},
        "other_account" => Passkey::OtherAccount {},
        "failed" => Passkey::Failed {
            why: [
                "unknown_passkey",
                "not_trusted",
                "account_newer",
                "no_such_account",
                "window_failed",
            ]
            .into_iter()
            .find(|it| of["why"] == *it)
            .expect("the home was told nothing for one of these"),
        },
        "refused" => Passkey::Refused {
            says: string(&of["says"]),
        },
        other => panic!("{other}"),
    }
}

fn note(json: &Json) -> Note {
    let (name, of) = json.as_object().unwrap().iter().next().unwrap();
    let says = || string(&of["says"]);
    let code = || string(&of["code"]);
    match name.as_str() {
        "waits" => Note::Waits {
            says: says(),
            code: code(),
            removed: of.get("removed").is_some(),
            passkey: of.get("passkey").map(passkey),
        },
        "later" => Note::Later { says: says() },
        "untrusted" => Note::Untrusted {},
        "another" => Note::Another {},
        "elsewhere" => Note::Elsewhere { says: says() },
        "refused" => Note::Refused {
            says: says(),
            code: code(),
        },
        "unreached" => Note::Unreached {},
        "unplaced" => Note::Unplaced {},
        "unrelayed" => Note::Unrelayed {},
        "not_this_time" => Note::NotThisTime {},
        "ended" => Note::Ended { code: code() },
        "no_home" => Note::NoHome {},
        "other_directory" => Note::OtherDirectory {},
        "unusable" => Note::Unusable {},
        "app_older" => Note::AppOlder {},
        "home_older" => Note::HomeOlder {},
        "unlike" => Note::Unlike {},
        "stopped" => Note::Stopped {},
        other => panic!("{other}"),
    }
}

/// The one of `all` that is written as `json`.
fn named<T: serde::Serialize>(json: &Json, all: impl IntoIterator<Item = T>) -> T {
    let mut all = all.into_iter();
    let it = all.find(|it| serde_json::to_value(it).unwrap() == *json);
    it.unwrap_or_else(|| panic!("{json}"))
}

fn terms(json: &Json) -> Box<TermsFace> {
    Box::new(TermsFace {
        version: string(&json["version"]),
        title: string(&json["title"]),
        text: string(&json["text"]),
    })
}

fn trouble(json: &Json) -> Trouble {
    let (name, of) = json.as_object().unwrap().iter().next().unwrap();
    match name.as_str() {
        "unreached" => Trouble::Unreached {},
        "too_often" => Trouble::TooOften {
            until: of["until"].as_u64(),
        },
        "closed" => Trouble::Closed {},
        "full" => Trouble::Full {},
        "disk" => Trouble::Disk {},
        other => panic!("{other}"),
    }
}

fn making_step(json: &Json) -> MakingStep {
    let name = || string(&json["name"]);
    let trouble = json.get("trouble").map(trouble);
    match text(&json["step"]) {
        "name" => MakingStep::Name {
            name: json.get("name").map(string),
            terms: json.get("terms").map(terms),
            trouble,
        },
        "passkey" => MakingStep::Passkey {
            name: name(),
            what: named(&json["what"], [Signs::New, Signs::Terms, Signs::Name]),
        },
        "code" => MakingStep::Code {
            name: name(),
            code: json.get("code").map(|it| Text(text(it).to_owned())),
            copied: json.get("copied").is_some(),
        },
        "saved" => MakingStep::Saved { name: name() },
        "working" => MakingStep::Working {
            name: name(),
            trouble,
        },
        "another" => MakingStep::Another {
            name: name(),
            why: named(&json["why"], [Reserved::Taken, Reserved::Reserved]),
        },
        "terms" => MakingStep::Terms {
            name: name(),
            terms: terms(&json["terms"]),
        },
        "finish" => MakingStep::Finish {
            name: name(),
            touches: spelled(&json["touches"]),
            why: json.get("why").map(|it| {
                let all = [
                    Unfinished::UnknownPasskey,
                    Unfinished::NoPasskey,
                    Unfinished::WindowFailed,
                    Unfinished::Unreached,
                    Unfinished::TooOften,
                ];
                named(it, all)
            }),
        },
        "failed" => MakingStep::Failed {
            name: json.get("name").map(string),
            why: named(
                &json["why"],
                [
                    Unmade::NoKey,
                    Unmade::NoWindow,
                    Unmade::Unfit,
                    Unmade::Clock,
                    Unmade::Refused,
                ],
            ),
        },
        other => panic!("{other}"),
    }
}

/// The page the host has, which is written as `json`.
fn page_of(json: &Json) -> Page {
    match text(&json["page"]) {
        "homes" => Page::Homes {
            homes: each(&json["homes"], |it| HomeRow {
                home: string(&it["home"]),
                name: string(&it["name"]),
                origin: string(&it["origin"]),
                by_link: it.get("by_link").is_some(),
                state: it.get("state").map(state),
                note: it.get("note").map(note),
                waiting: spelled(&it["waiting"]),
                is_new: it.get("new").is_some(),
                shown: it["shown"].as_bool().unwrap(),
            }),
            account: json.get("account").map(account),
            first: json.get("first").is_some(),
            adds: json.get("adds").is_some(),
            adding: json.get("adding").map(|it| {
                Box::new(Going {
                    home: it.get("home").map(string),
                    name: it.get("name").map(string),
                    origin: it.get("origin").map(string),
                    by_link: it.get("by_link").is_some(),
                    invited: it.get("invited").is_some(),
                    note: it.get("note").map(note),
                })
            }),
            offered: json.get("offered").map(|it| Text(text(it).to_owned())),
            passkey: json.get("passkey").is_some(),
            confirms: json.get("confirms").map(|it| {
                Box::new(LetsIn {
                    home: string(&it["home"]),
                    name: string(&it["name"]),
                    origin: string(&it["origin"]),
                    by_link: it.get("by_link").is_some(),
                    code: string(&it["code"]),
                    removed: it.get("removed").is_some(),
                })
            }),
            computer: json.get("computer").map(|it| {
                Box::new(Computer {
                    account: account(&it["account"]),
                    accounts: string(&it["accounts"]),
                    home: string(&it["home"]),
                    name: string(&it["name"]),
                    origin: string(&it["origin"]),
                    by_link: it.get("by_link").is_some(),
                    code: string(&it["code"]),
                })
            }),
            elsewhere: json.get("elsewhere").is_some(),
            named: json.get("named").is_some(),
        },
        "making" => Page::Making(MakingPage {
            accounts: string(&json["accounts"]),
            step: making_step(json),
        }),
        "update" => {
            let names = |name: &str| each(&json[name], string);
            let newer = string(&json["newer"]);
            Page::Update(match text(&json["step"]) {
                "asks" => UpdatePage::Asks {
                    this: string(&json["this"]),
                    newer,
                    older: names("older"),
                    unknown: names("unknown"),
                    unsent: names("unsent"),
                    why: json["why"].as_str().map(str::to_owned),
                    notes: string(&json["notes"]),
                },
                "fetching" => UpdatePage::Fetching { newer },
                "installing" => UpdatePage::Installing { newer },
                "fetched" => UpdatePage::Fetched {
                    newer,
                    command: string(&json["command"]),
                    copied: json.get("copied").is_some(),
                },
                other => panic!("{other}"),
            })
        }
        "sign_in" => Page::SignIn(match text(&json["step"]) {
            "start" => SignInPage::Start {
                accounts: string(&json["accounts"]),
                passkey: json.get("passkey").is_some(),
                first: json.get("first").is_some(),
                offered: json.get("offered").is_some(),
                left: json.get("left").map(|it| {
                    [Left::SignedOut, Left::Removed]
                        .into_iter()
                        .find(|left| serde_json::to_value(left).unwrap() == *it)
                        .expect("a person leaves so")
                }),
                yours: json.get("yours").map(string),
            },
            "passkey" => SignInPage::Passkey {
                accounts: string(&json["accounts"]),
            },
            "elsewhere" => SignInPage::Elsewhere {
                accounts: string(&json["accounts"]),
            },
            "waiting" => SignInPage::Waiting {
                accounts: string(&json["accounts"]),
            },
            "signing_in" => SignInPage::SigningIn {
                accounts: string(&json["accounts"]),
                held_up: json.get("held_up").is_some(),
            },
            "failed" => SignInPage::Failed {
                why: string(&json["why"]),
                passkey: json.get("passkey").is_some(),
                others: json.get("others").is_some(),
                yours: json.get("yours").map(string),
            },
            other => panic!("{other}"),
        }),
        "works" => Page::Works {
            later: json.get("later").is_some_and(|it| it == true),
        },
        "unsent" => Page::Unsent {
            leaving: [Leaving::Quit, Leaving::Newer]
                .into_iter()
                .find(|it| serde_json::to_value(it).unwrap() == json["leaving"])
                .expect("a person leaves so"),
            homes: cases(&json["homes"]).iter().map(string).collect(),
        },
        "sign_out" => Page::SignOut {
            unsent: each(&json["unsent"], string),
            others: json.get("others").is_some(),
            deadline: json["deadline"].as_u64(),
        },
        "stays" => Page::Stays {
            seen: [Seen::Dock, Seen::Clock, Seen::Panel, Seen::Nowhere]
                .into_iter()
                .find(|it| serde_json::to_value(it).unwrap() == json["seen"])
                .expect("the app is seen there"),
        },
        "notice" => Page::Notice(match text(&json["notice"]) {
            "card" => Notice::Card(Box::new(Over {
                title: string(&json["title"]),
                why: WHYS
                    .into_iter()
                    .find(|why| serde_json::to_value(why).unwrap() == json["why"])
                    .expect("a card ends so"),
                verdict: json
                    .get("verdict")
                    .map(|it| Verdict::parse(text(it)).unwrap()),
                answered_on: json.get("answered_on").map(|it| {
                    let on = AnsweredOn {
                        kind: match text(&it["kind"]) {
                            "device" => On::Device,
                            "browser" => On::Browser,
                            "chat" => On::Chat,
                            other => panic!("{other}"),
                        },
                        name: string(&it["name"]),
                    };
                    Box::new(on)
                }),
                undone: json.get("undone").map(string),
            })),
            "late" => Notice::Late {
                title: string(&json["title"]),
                says: string(&json["says"]),
            },
            "lost" => Notice::Lost {
                title: string(&json["title"]),
                again: json["again"].as_bool().unwrap(),
            },
            "undone" => Notice::Undone {
                title: string(&json["title"]),
                refusal: spelled(&json["refusal"]),
            },
            "not_finished" => Notice::NotFinished,
            "not_confirmed" => Notice::NotConfirmed,
            "not_kept" => Notice::NotKept {
                browser: json.get("browser").is_some(),
            },
            "unasked" => Notice::Unasked {
                accounts: string(&json["accounts"]),
            },
            "updated" => Notice::Updated {
                version: string(&json["version"]),
            },
            other => panic!("{other}"),
        }),
        "form" => Page::Form(Box::new(form::Shown {
            form: form_of(&json["form"]),
            accounts: string(&json["accounts"]),
            of: json
                .get("entry")
                .map(|it| form::Of::Entry(spelled(it)))
                .or_else(|| {
                    json.get("service").map(|it| {
                        form::Of::Service(form::Service::named(it.as_str().unwrap()).unwrap())
                    })
                }),
            done: json.get("done").map(|it| Done {
                op: string(&it["op"]),
                args: raw(&it["args"]),
                title: it.get("title").map(string),
                came: Came::from(answer_of(it)),
            }),
        })),
        other => panic!("{other}"),
    }
}

fn form_of(json: &Json) -> Form {
    let named = |form: &Form| serde_json::to_value(form).unwrap() == *json;
    Form::ALL
        .into_iter()
        .find(named)
        .expect("there is such a form")
}

fn raw(json: &Json) -> Raw {
    Raw::parse(&json.to_string()).unwrap()
}

/// What a call came to: `ok`, or `refusal`.
fn answer_of(json: &Json) -> Result<Raw, GateRejection> {
    match json.get("refusal") {
        Some(refusal) => Err(spelled(refusal)),
        None => Ok(raw(&json["ok"])),
    }
}

/// Every member of what `submit` was read of.
fn submit_json(submit: &Submit) -> Json {
    match submit {
        Submit::Update => json!({"page": "update"}),
        Submit::Homes(act) => json!({"page": "homes", "act": match act {
            HomesAct::Show { home } => json!({"show": {"home": home.as_str()}}),
            HomesAct::Add { address } => json!({"add": {"address": address.0}}),
            HomesAct::Rename { home, name } => {
                json!({"rename": {"home": home.as_str(), "name": name}})
            }
            HomesAct::Remove { home } => json!({"remove": {"home": home.as_str()}}),
            HomesAct::Confirm {
                home,
                in_browser: false,
            } => json!({"confirm": {"home": home.as_str()}}),
            HomesAct::Confirm {
                home,
                in_browser: true,
            } => json!({"confirm": {"home": home.as_str(), "in_browser": true}}),
            HomesAct::Browse { home } => json!({"browse": {"home": home.as_str()}}),
            HomesAct::Unlock => json!({"unlock": {}}),
            HomesAct::Stop => json!({"stop": {}}),
            HomesAct::Guide => json!({"guide": {}}),
            HomesAct::SignOut => json!({"sign_out": {}}),
            HomesAct::SignIn => json!({"sign_in": {}}),
            HomesAct::AddComputer => json!({"add_computer": {}}),
            HomesAct::Phone => json!({"phone": {}}),
            HomesAct::New => json!({"new": {}}),
            HomesAct::Lost => json!({"lost": {}}),
        }}),
        Submit::Making(act) => json!({"page": "making", "act": match act {
            MakingAct::Make { name, terms } => json!({"make": {"name": name, "terms": terms}}),
            MakingAct::Copy => json!({"copy": {}}),
            MakingAct::Saved => json!({"saved": {}}),
            MakingAct::Yes => json!({"yes": {}}),
            MakingAct::Show => json!({"show": {}}),
            MakingAct::Rename { name } => json!({"rename": {"name": name}}),
            MakingAct::Accept { terms } => json!({"accept": {"terms": terms}}),
            MakingAct::GoOn => json!({"go_on": {}}),
            MakingAct::Another => json!({"another": {}}),
            MakingAct::Again => json!({"again": {}}),
            MakingAct::Browse => json!({"browse": {}}),
            MakingAct::Cancel => json!({"cancel": {}}),
        }}),
        Submit::LetGo => json!({"page": "works", "act": {"let_go": {}}}),
        Submit::Leave { .. } => json!({"page": "unsent"}),
        Submit::SignOut { removes: false } => json!({"page": "sign_out", "act": {"sign_out": {}}}),
        Submit::SignOut { removes: true } => json!({"page": "sign_out", "act": {"remove": {}}}),
        Submit::Quit => json!({"page": "stays"}),
        Submit::SignIn(act) => json!({"page": "sign_in", "act": match act {
            SignInAct::Start => json!({"start": {}}),
            SignInAct::Browse => json!({"browse": {}}),
            SignInAct::Remove => json!({"remove": {}}),
            SignInAct::Phone => json!({"phone": {}}),
            SignInAct::New => json!({"new": {}}),
            SignInAct::Lost => json!({"lost": {}}),
            SignInAct::Cancel => json!({"cancel": {}}),
        }}),
    }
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
        "forms",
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
        // A form sends nothing.
        for case in group.get("taken").map(cases).into_iter().flatten() {
            let submit = Submit::read(&page, &value(&submitted(case)));
            let taken = submit.map(|submit| submit_json(&submit));
            assert_eq!(taken, Ok(submitted(case)), "{why}: {case}");
        }
        for case in cases(&group["refused"]) {
            let refused = Submit::read(&page, &value(&submitted(case))).err();
            let field = refused.map(|unfit| unfit.0);
            assert_eq!(field, case["field"].as_str(), "{why}: {case}");
        }
    }
    assert_eq!(pages.len(), 10, "every page there is");
}

#[test]
fn a_host_counts_as_the_vector_says() {
    let vectors = vectors();
    let limits = vectors.section("limits");
    let counts = json!({
        "guard_ms": GUARD_MS,
        "token_bytes": TOKEN_BYTES,
        "name_chars": MAX_NAME_CHARS,
        "address_chars": MAX_ADDRESS_CHARS,
        "listed": MAX_LISTED,
        "form_calls": MAX_FORM_CALLS,
        "passkey_room_px": ROOM_PX,
    });
    assert_eq!(*limits, counts);

    let whys = serde_json::to_value(WHYS).unwrap();
    assert_eq!(whys, *vectors.section("whys"));
}

/// The one table of what each form may call.
#[test]
fn a_form_calls_what_the_vector_says_and_no_other() {
    let vectors = vectors();
    let table: Vec<Json> = Form::ALL
        .iter()
        .map(|form| {
            let mut row = json!({"form": form, "operations": form.operations()});
            if let Some(stream) = form.follows() {
                row["follows"] = stream.into();
            }
            row
        })
        .collect();
    assert_eq!(table, vectors.cases("forms"));
}

fn read(message: String) -> Result<FromSystem, prism_host::Unfit> {
    FromSystem::read(Zeroizing::new(message)).map(|(_, said)| said)
}

/// The command a response comes by, by its name.
fn command(name: &str) -> Command {
    let mut all = Command::ALL.into_iter();
    all.find(|command| command.name() == name).expect(name)
}

#[test]
fn what_a_document_says_is_of_one_command_or_is_none() {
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
        let mut message = case["says"].clone();
        message["token"] = TOKEN.into();
        message["arm"] = 1.into();
        let said = read(message.to_string()).unwrap();
        let came = match &said {
            FromSystem::Submit { submit, .. } => Some(Submit::read(&page, submit)),
            _ => None,
        };
        let showing = Showing {
            token: TOKEN.to_owned(),
            seq: 1,
            rests: false,
            home: None,
        };
        let mut desk = Desk::new(&vectors());
        let acts = desk.surface.queue_page(None, page.clone(), desk.now()).1;
        desk.done(acts);
        desk.passes(GUARD_MS);
        message["token"] = desk.tokens[0].as_str().into();
        let acts = desk.respond(command(by(&message)), &message);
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
            assert!(case["says"].to_string().contains(typed));
            assert!(!printed.contains(typed), "{}: {printed}", case["why"]);
            assert!(!told.contains(typed), "{}: {told}", case["why"]);
        }
        assert_eq!(acts.len(), 1, "it was read, or it was said why not");
    }
}

/// The command that `message` comes by.
fn by(message: &Json) -> &'static str {
    match text(&message["t"]) {
        "verdict" => "system_verdict",
        "submit" => "system_submit",
        "answer" => "system_answer",
        "closed" => "system_closed",
        _ => "system_call",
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
    /// The last thing a form asked for.
    asked: Option<Asked>,
    /// The last card that was to be settled, and the last prompt.
    settling: Option<(Home, CardId)>,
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
            account: account(&it["account"]),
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
            asked: None,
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
            at: Home::parse(text(origin)).unwrap(),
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
                    self.settling = Some((settle.home.clone(), settle.card));
                    json!({"settle": settle_json(&settle)})
                }
                Act::Prompt(face) => {
                    let title = face.title.clone();
                    self.prompt = Some(face);
                    json!({"prompt": title})
                }
                Act::EndPrompt(_) => json!({"end_prompt": true}),
                Act::Submitted { submit, .. } => json!({"submit": submit_json(&submit)}),
                Act::Begins => json!({"begins": true}),
                Act::Call { asked, op, args } => {
                    self.asked = Some(asked);
                    json!({"call": {"op": op, "args": read_json(args.as_str())}})
                }
                Act::Looks { asked, name } => {
                    self.asked = Some(asked);
                    json!({"looks": name})
                }
                Act::Copy { asked, text } => {
                    self.asked = Some(asked);
                    json!({"copy": text.0})
                }
                Act::Visit { asked } => {
                    self.asked = Some(asked);
                    json!({"visit": true})
                }
                Act::SignOut { asked } => {
                    self.asked = Some(asked);
                    json!({"sign_out": true})
                }
                Act::Remove { device, .. } => json!({"remove": device}),
                Act::Answered { yes, .. } => json!({"answer": yes}),
                Act::Closed { .. } => json!({"unanswered": true}),
                Act::Anew { .. } => continue,
                Act::Unmade => panic!("the surface is made"),
            });
        }
        for window in windows {
            let now = self.now();
            let acts = match window {
                Act::Create(instance) => {
                    self.instance = instance;
                    assert!(self.surface.has_front(true, now).is_none());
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
        let by = command(step.get("command").map_or_else(|| by(&message), text));
        if step.get("document").is_none() {
            return self.respond(by, &message);
        }
        self.instance += 1;
        let acts = self.respond(by, &message);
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
        const HAPPENS: [&str; 19] = [
            "card",
            "page",
            "ask",
            "passes_ms",
            "disturbed",
            "front",
            "says",
            "settled",
            "finished",
            "resumes",
            "own",
            "presence",
            "reaches",
            "locks",
            "leaves",
            "over",
            "answers",
            "changes",
            "withdrawn",
        ];
        let now = self.now();
        match kind_of(step, &HAPPENS) {
            ("card", card) => {
                let card = Card::read(&value(card)).unwrap();
                self.surface.card(self.place(&step["home"]), card, now)
            }
            ("page", page) => {
                let place = step.get("home").map(|home| self.place(home));
                let (number, acts) = self.surface.queue_page(place, page_of(page), now);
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
                let told = self.surface.disturbed(now);
                told.into_iter().map(Act::Tell).collect()
            }
            ("front", is) => {
                let told = self.surface.has_front(is.as_bool().unwrap(), now);
                told.into_iter().map(Act::Tell).collect()
            }
            ("says", _) => self.says(step),
            ("settled", with) => {
                let (home, card) = self.settling.as_ref().expect("a card was to be settled");
                self.surface.settled(home, *card, came(with), now)
            }
            ("finished", with) => match came(with) {
                Ok(()) => self.surface.close(self.number, now),
                Err(why) => self.surface.finish(self.number, why, now),
            },
            ("answers", call) => {
                let id = integer(&call["id"]);
                let asked = self.asked.expect("something was asked for");
                let told = self.surface.came(Asked { id, ..asked }, answer_of(call));
                told.into_iter().map(Act::Tell).collect()
            }
            ("changes", lost) => {
                let lost = lost.as_bool().unwrap();
                let told = self.surface.changes(self.number, lost);
                told.into_iter().map(Act::Tell).collect()
            }
            ("resumes", _) => self.surface.resume(now),
            ("own", card) => {
                let home = Home::parse(text(&step["home"])).unwrap();
                let card = CardId::parse(text(card)).unwrap();
                let waits = Waits {
                    again: step.get("again").is_some(),
                    filled: step.get("filled").is_some(),
                };
                self.surface.own(&home, card, waits, now)
            }
            ("presence", presence) => self.decided(presence),
            ("reaches", is) => {
                let home = Home::parse(text(&step["home"])).unwrap();
                self.surface.reaches(&home, is.as_bool().unwrap(), now)
            }
            ("locks", _) => {
                self.watch.enter(DeviceState::Locked);
                assert!(!self.keys.is_unlocked());
                let mut acts = self.surface.locked(true, now);
                acts.extend(self.surface.undecided(now));
                acts
            }
            ("leaves", stays) => {
                let told = self.surface.leaves(self.instance, now);
                assert_eq!(told.is_some(), stays.as_bool().unwrap());
                told.unwrap_or_default()
            }
            ("over", home) => {
                let home = Home::parse(text(home)).unwrap();
                self.surface.over(&home, step.get("ends").is_none(), now)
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
