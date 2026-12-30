// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every example of a catalog, made through every surface that offers its
//! operation: in process, over HTTP and over `/sync`. What the handler was
//! given, which step refused a call and with what, and what its caller was
//! answered are the same on each. The catalog's own examples are held to it,
//! and so are those of a family that has every shape there is.

use std::collections::{BTreeMap, BTreeSet};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};

use contracts_gen::emit::schema::arguments;
use contracts_gen::model::{Case, Family, Operation, Type};
use contracts_gen::shape;
use contracts_gen::stub_home::session::{FRAME_BYTES, fits};
use contracts_gen::stub_home::sync::{Call, FromHome, FromKernel, Place, Sub, Unsub};
use contracts_gen::stub_home::websocket::Incoming;
use contracts_gen::stub_home::{
    CLASSES, Caller, Heard, MAX_BODY_BYTES, Made, Rejection, STAGES, StubHome, spelled,
};
use serde_json::value::RawValue;
use serde_json::{Value, json};

use crate::suite::{Suite, admits, is_on, is_open_to_a_kernel};
use crate::support::{As, Http, Kernel, read, rejection};

type Came = Result<String, Rejection>;

/// A way a call is made.
trait Surface {
    fn name(&self) -> &'static str;

    /// Whether it offers `op`, whoever asks for it.
    fn offers(&self, op: &Operation) -> bool {
        is_on(&op.planes, "external")
    }

    /// Whether whoever calls through it is asked to sign for what is signed
    /// for: everybody but a turn, whose person is asked on a card of its own.
    fn signs(&self) -> bool {
        true
    }

    fn call(&mut self, made: &Made<'_>) -> Came;
}

struct InProcess<'h>(&'h StubHome, Caller);

impl Surface for InProcess<'_> {
    fn name(&self) -> &'static str {
        "in process"
    }

    fn offers(&self, op: &Operation) -> bool {
        is_on(&op.planes, self.1.plane())
    }

    fn signs(&self) -> bool {
        self.1 != Caller::Turn
    }

    fn call(&mut self, made: &Made<'_>) -> Came {
        self.0.call(self.1, made)
    }
}

/// `POST /api/v2/call/<name>`.
struct OverHttp(Http, As);

impl Surface for OverHttp {
    fn name(&self) -> &'static str {
        "HTTP"
    }

    fn call(&mut self, made: &Made<'_>) -> Came {
        let mut beside = Vec::new();
        beside.extend(made.idem.map(|key| ("idempotency-key", key)));
        beside.extend(made.confirmation.map(|card| ("cyfr-confirmation", card)));
        let path = format!("/api/v2/call/{}", made.name);
        let answered = self.0.posts(self.1, &path, &beside, made.args);
        assert_eq!(answered.header("cache-control"), Some("no-store"));
        if answered.status == 200 {
            return Ok(answered.body);
        }
        let why = rejection(&serde_json::from_str(&answered.body).unwrap());
        assert_eq!(answered.status, why.status(), "{why:?}");
        Err(why)
    }
}

/// A `call` of `/sync`, which has a key whatever it is of.
struct OverSync(Kernel, u64);

impl Surface for OverSync {
    fn name(&self) -> &'static str {
        "/sync"
    }

    /// One that HTTP's door alone takes is not offered here, whoever asks.
    fn offers(&self, op: &Operation) -> bool {
        is_on(&op.planes, "external") && !op.is_http_alone()
    }

    fn call(&mut self, made: &Made<'_>) -> Came {
        self.1 += 1;
        // Under the same key it would be the same call.
        static KEYS: AtomicU64 = AtomicU64::new(0);
        let own = format!("own {}", KEYS.fetch_add(1, Ordering::Relaxed));
        let call = FromKernel::Call(Call::of(
            self.1,
            made.name.to_owned(),
            RawValue::from_string(made.args.to_owned()).unwrap(),
            made.idem.unwrap_or(&own).to_owned(),
            made.confirmation.map(str::to_owned),
        ));
        self.0.says(&call);
        let FromHome::Ret(ret) = self.0.frame() else {
            panic!("a call is answered with a ret")
        };
        assert_eq!(ret.id, self.1);
        match ret.refusal {
            Some(why) => Err(why),
            None => Ok(ret.ok.unwrap().get().to_owned()),
        }
    }
}

/// The surfaces of the home at `host` for a person, for their chat, which has
/// a token and no session, or for nobody, whom no socket is kept open for.
fn surfaces(home: &StubHome, host: SocketAddr, who: As) -> Vec<Box<dyn Surface + '_>> {
    let caller = match who {
        As::Person => Caller::Person,
        As::Channel => Caller::Channel,
        As::Nobody => Caller::Nobody,
    };
    let mut surfaces: Vec<Box<dyn Surface>> = vec![
        Box::new(InProcess(home, caller)),
        Box::new(OverHttp(Http::connects(host), who)),
    ];
    if who != As::Nobody {
        let mut kernel = Kernel::connects(host, who);
        assert!(matches!(kernel.frame(), FromHome::Ready(_)));
        surfaces.push(Box::new(OverSync(kernel, 0)));
    }
    surfaces
}

/// Every surface that offers `op` to someone it admits, the runs and turns
/// that may call it among them.
fn offering<'h>(
    home: &'h StubHome,
    host: SocketAddr,
    op: &Operation,
) -> Vec<Box<dyn Surface + 'h>> {
    let whose = [As::Person, As::Channel, As::Nobody].into_iter();
    let mut all: Vec<Box<dyn Surface>> = whose
        .filter(|who| admits(&op.caller, *who))
        .flat_map(|who| surfaces(home, host, who))
        .collect();
    all.push(Box::new(InProcess(home, Caller::Run)));
    all.push(Box::new(InProcess(home, Caller::Turn)));
    all.retain(|surface| surface.offers(op));
    assert!(!all.is_empty(), "nobody may call {}", op.name);
    all
}

/// What a call that waits for its person is refused with: its class, its
/// step and its reason.
const WAITS: [&str; 3] = ["confirmation_required", "fresh", "confirmation_required"];

/// Whether `came` is a refusal of one class, at one stage and for one reason.
fn is_refused_with(came: &Came, with: [&str; 3]) -> bool {
    came.as_ref()
        .is_err_and(|why| [&*why.class, &*why.stage, &*why.reason] == with)
}

fn made<'c>(name: &'c str, args: &'c str) -> Made<'c> {
    Made {
        name,
        args,
        idem: None,
        confirmation: None,
    }
}

/// The least an operation is called with.
fn least(examples: &Value) -> String {
    spelled(&examples["calls"][0]["args"]).to_string()
}

/// One call through `surface`: what the handler was given of it, whether it
/// waited for its person, and how it was answered. One that waits is made
/// again naming the card: its person signed it, whoever calls.
fn through(
    home: &StubHome,
    surface: &mut dyn Surface,
    name: &str,
    args: &str,
) -> (Vec<Heard>, bool, Came) {
    let first = surface.call(&made(name, args));
    let Some(card) = first.as_ref().err().and_then(|why| why.card.clone()) else {
        return (home.heard(), false, first);
    };
    assert_eq!(
        home.heard(),
        [],
        "{name}: nothing is done before it is signed for"
    );
    let again = surface.call(&Made {
        confirmation: Some(&card),
        ..made(name, args)
    });
    (home.heard(), true, again)
}

/// Runs `work` with each suite and the address its home is served at.
fn on_both(work: impl Fn(&Suite, SocketAddr)) {
    for suite in Suite::both() {
        suite.home.while_served(|host| work(&suite, host)).unwrap();
    }
}

#[test]
fn every_example_is_the_same_call_on_every_surface() {
    for suite in Suite::both() {
        let home = &suite.home;
        let mut calls = BTreeMap::<&'static str, usize>::new();
        let served = home.while_served(|host| {
            for (_, op, examples) in suite.operations() {
                let mut surfaces = offering(home, host, op);
                for case in examples["calls"].as_array().unwrap() {
                    let args = spelled(&case["args"]).to_string();
                    let why = format!("{}: {}", op.name, case["why"]);
                    let mut first: Option<Came> = None;
                    for surface in &mut surfaces {
                        let on = surface.name();
                        // What no frame holds a kernel does not send: it has
                        // HTTP for that.
                        if on == "/sync" && args.len() + 256 > FRAME_BYTES {
                            continue;
                        }
                        // And what is more than HTTP takes is no call at all.
                        if on == "HTTP" && args.len() > MAX_BODY_BYTES {
                            continue;
                        }
                        let (heard, waited, came) =
                            through(home, surface.as_mut(), &op.name, &args);
                        *calls.entry(on).or_default() += 1;
                        match (case["expect"].as_str().unwrap(), &came) {
                            ("accepted", Ok(_)) => {
                                let given = Heard {
                                    name: op.name.clone(),
                                    args: args.clone(),
                                };
                                assert_eq!(heard, [given], "{why}, {on}");
                                // It waited for a signature exactly when it is
                                // to be signed for.
                                let signed = op.fresh.is_some() && surface.signs();
                                assert_eq!(waited, signed, "{why}, {on}");
                            }
                            ("refused", Err(refused)) => {
                                let met = (&*refused.class, &*refused.stage);
                                assert_eq!(met, ("invalid_argument", "shaped"), "{why}, {on}");
                                assert!(heard.is_empty(), "{why}, {on}");
                            }
                            (expected, came) => {
                                panic!("{why}, {on}: {expected}, and came {came:?}")
                            }
                        }
                        let first = first.get_or_insert_with(|| came.clone());
                        assert_eq!(came, *first, "{why}, {on}");
                    }
                }
            }
        });
        served.unwrap();
        let calls = |on: &str| calls.get(on).copied().unwrap_or_default();
        for on in ["in process", "HTTP", "/sync"] {
            assert!(calls(on) >= 30, "{}: {on}, {}", suite.name, calls(on));
        }
    }
}

/// What each family's own file declares, held to by a reading of it that
/// none of the generator's code has a part in: JSON Schema's.
fn schema_of(written: &Value, kind: &Value) -> jsonschema::Validator {
    let mut schema = kind.clone();
    // A family that names no type of its own has none to refer to.
    if let Some(defs) = written.get("$defs") {
        schema["$defs"] = defs.clone();
    }
    jsonschema::draft202012::new(&schema).unwrap()
}

/// The answers and the items among `examples` that are not as `family`
/// declares them.
fn undeclared(written: &Value, family: &Family, examples: &Value) -> Vec<String> {
    let mut wrong = Vec::new();
    let mut hold = |name: &str, declared: &Value, kind: &Type, value: &Value| {
        if !schema_of(written, declared).is_valid(value) {
            wrong.push(format!("{name}: its schema refuses it"));
        }
        // And how Prima's own types are written, and how long a document is,
        // which no schema says.
        if let Err(why) = shape::judge(family, name, kind, value) {
            wrong.push(format!("{name}: {why:?}"));
        }
    };
    let names = |value: &Value| -> BTreeSet<String> {
        value
            .as_object()
            .into_iter()
            .flatten()
            .map(|(name, _)| name.clone())
            .collect()
    };
    let mut missing = Vec::new();
    for op in &family.operations {
        let own = &examples["operations"][&op.name]["answers"];
        let declared = &written["operations"][&op.name]["answers"];
        if names(own) != names(declared) {
            missing.push(format!("{}: not every variant is answered", op.name));
        }
        for (answer, kind) in &op.answers {
            for size in ["least", "most"] {
                let value = spelled(&own[answer][size]);
                let name = format!("{} {answer} {size}", op.name);
                if names(&value) != BTreeSet::from([answer.clone()]) {
                    missing.push(format!("{name}: it is no answer of that name"));
                }
                hold(&name, &declared[answer], kind, &value[answer]);
            }
        }
    }
    for stream in &family.streams {
        let declared = &written["streams"][&stream.name]["item"];
        for size in ["least", "most"] {
            let mut value = spelled(&examples["streams"][&stream.name]["items"][size]);
            if stream.is_projection() {
                value = value["item"]["data"].take();
            }
            let kind = Type::Ref(stream.item.clone());
            hold(&format!("{} {size}", stream.name), declared, &kind, &value);
        }
    }
    missing.extend(wrong);
    missing
}

#[test]
fn every_answer_and_item_is_as_its_owner_declared_it() {
    let mut held = 0;
    for suite in Suite::both() {
        for family in suite.home.families() {
            let examples = suite.examples(&family.name);
            let wrong = undeclared(&suite.written[&family.name], family, &examples);
            assert_eq!(wrong, [] as [String; 0], "{}", suite.name);
            held += family.operations.len() + family.streams.len();
        }
    }
    assert!(held >= 10 + 10, "{held}");
}

/// The check above notices what is wrong, and a home does not answer with it.
#[test]
fn an_answer_that_is_not_as_declared_is_noticed() {
    let plant = |suite: &Suite, family: &str, at: &str, change: &dyn Fn(&mut Value)| {
        let mut examples = suite.examples(family);
        change(
            examples
                .pointer_mut(at)
                .unwrap_or_else(|| panic!("no {at}")),
        );
        let families = suite.home.families();
        let own = families.iter().find(|it| it.name == family).unwrap();
        let wrong = undeclared(&suite.written[family], own, &examples);
        let home = StubHome::of(vec![own.clone()], String::new(), |_| {
            Ok(examples.to_string())
        });
        assert!(home.is_err(), "{family} at {at}: a home answers with it");
        wrong
    };
    let without = |name: &'static str| {
        move |value: &mut Value| {
            value.as_object_mut().unwrap().remove(name).unwrap();
        }
    };
    let (catalog, golden) = (Suite::catalog(), Suite::golden());
    let stop = "/operations/thread.stop/answers/stopped/least/stopped";
    let wrong = plant(&catalog, "thread", stop, &without("turn"));
    assert_eq!(wrong.len(), 2, "{wrong:?}");
    assert_eq!(wrong[0], "thread.stop stopped least: its schema refuses it");
    for (suite, family, at, change) in [
        (
            &catalog,
            "thread",
            "/operations/thread.stop/answers/stopped/most",
            &without("stopped") as &dyn Fn(&mut Value),
        ),
        (
            &catalog,
            "thread",
            "/operations/thread.stop/answers/idle/least/idle",
            &|it| it["more"] = json!(1),
        ),
        (&catalog, "thread", stop, &|it| it["turn"] = json!("turn_x")),
        (
            &catalog,
            "system",
            "/streams/system.cards/items/least",
            &without("state"),
        ),
        (
            &catalog,
            "message",
            "/operations/message.send/answers/sent/most/sent",
            &|it| it["seq"] = json!(0),
        ),
        (
            &golden,
            "note",
            "/operations/note.write/answers/kept/most/kept",
            &|it| it["meta"] = json!({ "a": "a".repeat(600) }),
        ),
        (&golden, "note", "/streams/note.words/items", &|it| {
            it["least"] = json!("")
        }),
    ] {
        let wrong = plant(suite, family, at, change);
        assert!(!wrong.is_empty(), "{family} at {at}");
    }
}

#[test]
fn every_answer_is_the_same_on_every_surface() {
    on_both(|suite, host| {
        let home = &suite.home;
        for (_, op, examples) in suite.operations() {
            let args = least(&examples);
            let mut surfaces = offering(home, host, op);
            for (answer, sizes) in examples["answers"].as_object().unwrap() {
                for size in ["least", "most"] {
                    let whole = spelled(&sizes[size]).to_string();
                    home.answers(&op.name, Ok(whole.clone()));
                    for surface in &mut surfaces {
                        let (.., came) = through(home, surface.as_mut(), &op.name, &args);
                        let on = surface.name();
                        // One that no frame holds is told to be so, and is
                        // whole wherever there is none.
                        if on == "/sync" && !fits(&whole) {
                            let why = came.unwrap_err();
                            assert_eq!(why.reason, "answer_too_large", "{} {answer}", op.name);
                            continue;
                        }
                        assert_eq!(came, Ok(whole.clone()), "{} {answer}, {on}", op.name);
                    }
                }
            }
            // What its owner refuses is told alike too, whatever the class.
            for (class, _) in CLASSES {
                if class == "confirmation_required" {
                    continue;
                }
                let why = Rejection::new(class, "handler", "of_the_owner", "It is not done.");
                home.answers(&op.name, Err(why.clone()));
                for surface in &mut surfaces {
                    let (.., came) = through(home, surface.as_mut(), &op.name, &args);
                    assert_eq!(came, Err(why.clone()), "{}, {}", op.name, surface.name());
                }
            }
        }
    });
}

/// Which step a call of `op` by `who` is refused at, and how, whatever its
/// arguments: none for one that is let on.
fn refused_for(op: &Operation, surface: &dyn Surface, who: As) -> Option<[&'static str; 3]> {
    if !surface.offers(op) {
        return Some(["not_found", "known", "not_offered_here"]);
    }
    if admits(&op.caller, who) {
        return None;
    }
    Some(if who == As::Nobody {
        ["unauthenticated", "who", "not_signed_in"]
    } else {
        ["forbidden", "who", "caller_not_allowed"]
    })
}

/// What is refused for another reason than its arguments, by the same step
/// wherever it is asked.
#[test]
fn who_may_not_is_told_so_by_the_same_step() {
    on_both(|suite, host| {
        let home = &suite.home;
        let mut told = BTreeSet::new();
        for who in [As::Nobody, As::Channel, As::Person] {
            let mut surfaces = surfaces(home, host, who);
            for (_, op, examples) in suite.operations() {
                let args = least(&examples);
                for surface in &mut surfaces {
                    let on = format!("{} as {who:?}, {}", op.name, surface.name());
                    let Some(refused) = refused_for(op, surface.as_ref(), who) else {
                        continue;
                    };
                    let came = surface.call(&made(&op.name, &args));
                    assert!(is_refused_with(&came, refused), "{on}: {came:?}");
                    told.insert((refused[0], surface.name()));
                }
            }
            for surface in &mut surfaces {
                for name in ["message.gone", "system.cards"] {
                    let why = surface.call(&made(name, "{}")).unwrap_err();
                    assert_eq!(why.class, "not_found", "{name}, {}", surface.name());
                }
            }
        }
        // A run and a turn are offered what is on their plane, and no more.
        for (_, op, examples) in suite.operations() {
            for caller in [Caller::Run, Caller::Turn] {
                let mut own = InProcess(home, caller);
                let came = own.call(&made(&op.name, &least(&examples)));
                let on = format!("{} by {caller:?}", op.name);
                if !own.offers(op) {
                    let not_offered = ["not_found", "known", "not_offered_here"];
                    assert!(is_refused_with(&came, not_offered), "{on}: {came:?}");
                } else if op.fresh.is_some() && caller != Caller::Turn {
                    // What is signed for waits for its person, and a run would
                    // be told of the card too. A turn is not asked to sign.
                    assert!(is_refused_with(&came, WAITS), "{on}: {came:?}");
                } else {
                    assert!(came.is_ok(), "{on}: {came:?}");
                }
            }
        }
        home.heard();
        let doors = [
            ("unauthenticated", "HTTP"),
            ("forbidden", "HTTP"),
            ("forbidden", "/sync"),
        ];
        for told_there in doors {
            assert!(told.contains(&told_there), "{}: {told_there:?}", suite.name);
        }
        // Over the socket, nobody has none of it.
        let mut kernel = Kernel::connects(host, As::Nobody);
        let FromHome::Revoke(revoke) = kernel.frame() else {
            panic!("there is nobody")
        };
        assert_eq!(revoke.reason, "no_session");
        assert_eq!(kernel.hears(), Incoming::Close(Some(1000)));
    });
}

/// A card is one call's, and it lets no other one on.
#[test]
fn a_signature_is_for_the_call_it_was_asked_for() {
    on_both(|suite, host| {
        let home = &suite.home;
        let (mut signed_for, mut told_of_it) = (0, 0);
        let operations = suite.operations().into_iter();
        for (_, op, examples) in operations.filter(|(_, op, _)| op.fresh.is_some()) {
            if !admits(&op.caller, As::Person) {
                continue;
            }
            let args = least(&examples);
            // The same call but for one space is another.
            let other = args.replacen('{', "{ ", 1);
            for surface in &mut surfaces(home, host, As::Person) {
                let mut card = |args: &str, confirmation: Option<&str>| {
                    let of = made(&op.name, args);
                    let why = surface.call(&Made { confirmation, ..of }).unwrap_err();
                    assert_eq!(
                        (&*why.class, &*why.stage),
                        ("confirmation_required", "fresh")
                    );
                    why.card.unwrap()
                };
                let (own, others) = (card(&args, None), card(&other, None));
                assert_ne!(own, others, "{}", op.name);
                assert_eq!(card(&args, Some(&others)), own, "{}", op.name);
                assert_eq!(card(&other, Some(&own)), others, "{}", op.name);
                assert_eq!(home.heard(), [], "{}, {}", op.name, surface.name());
                signed_for += 1;
            }
            // Whoever cannot sign is held to the same card as their person:
            // one that names another call's card is told of this call's own,
            // and nothing is done.
            let card = |args: &str| {
                let asked = home.call(Caller::Person, &made(&op.name, args));
                asked.unwrap_err().card.unwrap()
            };
            let (own, others) = (card(&args), card(&other));
            for caller in [Caller::Channel, Caller::Turn] {
                // A turn is not asked to sign: where it may make the call at
                // all, its person is asked about it on a card of its own.
                if caller == Caller::Turn && is_on(&op.planes, caller.plane()) {
                    continue;
                }
                let named = Made {
                    confirmation: Some(&others),
                    ..made(&op.name, &args)
                };
                let why = home.call(caller, &named).unwrap_err();
                let on = format!("{} by {caller:?}", op.name);
                match &*why.class {
                    "confirmation_required" => {
                        assert_eq!(why.card.as_deref(), Some(&*own), "{on}");
                        told_of_it += 1;
                    }
                    // One it is not offered to, or does not admit.
                    class => {
                        let offered = is_on(&op.planes, caller.plane());
                        let expected = if offered { "forbidden" } else { "not_found" };
                        assert_eq!(class, expected, "{on}");
                    }
                }
            }
            assert_eq!(home.heard(), [], "{}", op.name);
        }
        // In process, over HTTP and over the socket.
        let signable = suite.operations().into_iter();
        let signable = signable
            .filter(|(_, op, _)| op.fresh.is_some() && admits(&op.caller, As::Person))
            .count();
        assert_eq!(signed_for, 3 * signable, "{}", suite.name);
        assert!(signable > 0 || suite.name != "the catalog");
        // The catalog signs for nothing but a person's own calls: the
        // generator's own family has one a chat makes too.
        assert_eq!(
            told_of_it > 0,
            suite.name != "the catalog",
            "{}",
            suite.name
        );
    });
}

/// A key is one call's, whichever surface it is asked again on.
#[test]
fn a_call_is_done_once_under_its_key_on_whichever_surface() {
    on_both(|suite, host| {
        let home = &suite.home;
        let mut reused = 0;
        for (at, (_, op, examples)) in suite.operations().into_iter().enumerate() {
            let args = least(&examples);
            let key = format!("k{at}");
            let mut surfaces = offering(home, host, op);
            let asks = |surface: &mut dyn Surface, args: &str| {
                let mut keyed = Made {
                    idem: Some(&key),
                    ..made(&op.name, args)
                };
                let first = surface.call(&keyed);
                let Some(card) = first.as_ref().err().and_then(|why| why.card.clone()) else {
                    return first;
                };
                keyed.confirmation = Some(&card);
                surface.call(&keyed)
            };
            let answers: Vec<Came> = surfaces
                .iter_mut()
                .map(|surface| asks(surface.as_mut(), &args))
                .collect();
            let heard = home.heard().len();
            let another = args.replacen('{', "{ ", 1);
            let another = asks(surfaces[0].as_mut(), &another);
            let reason = |came: &Came| {
                let why = came.as_ref().err().cloned();
                why.map(|why| (why.stage, why.reason))
            };
            let once = |reason: &str| Some(("once".to_owned(), reason.to_owned()));
            match op.replay.as_str() {
                "safe" => assert_eq!((heard, home.heard().len()), (answers.len(), 1)),
                replay => {
                    assert_eq!(heard, 1, "{}", op.name);
                    for again in &answers[1..] {
                        if replay == "keyed" {
                            assert_eq!(*again, answers[0], "{}", op.name);
                        } else {
                            assert_eq!(reason(again), once("already_answered"), "{}", op.name);
                        }
                    }
                    assert_eq!(
                        reason(&another),
                        once("idempotency_key_reused"),
                        "{}",
                        op.name
                    );
                    reused += 1;
                }
            }
        }
        assert!(
            reused > 0,
            "{}: no key was asked for another call",
            suite.name
        );
    });
}

/// What reads only because its reader is careless is refused as the Gate
/// refuses it: a member given twice, and a text that is as long as one of
/// Prima's types and is none.
#[test]
fn what_the_gate_does_not_read_is_no_call_on_any_surface() {
    const ID: &str = "01a09fee-045b-770b-b745-a62792bb8798";
    let suite = Suite::catalog();
    let home = &suite.home;
    let served = home.while_served(|host| {
        let operations = suite.operations();
        for (name, args) in [
            ("message.send", r#"{"body":"Hi","body":"Ho"}"#.to_owned()),
            (
                "message.send",
                format!(r#"{{"thread":"thr_{}","body":"Hi"}}"#, "x".repeat(36)),
            ),
            (
                "message.send",
                format!(r#"{{"thread":"msg_{ID}","body":"Hi"}}"#),
            ),
            ("thread.stop", format!(r#"{{"thread":"sth_{ID}"}}"#)),
            (
                "thread.stop",
                format!(r#"{{"thread":"thr_{}"}}"#, ID.replace("-770b", "-470b")),
            ),
            ("entry.inspect", r#"{"entry":"r:local.Weather"}"#.to_owned()),
            (
                "run.start",
                r#"{"entry":"r:local.http","function":"f","input":{"a":[{"b":1,"b":2}]}}"#
                    .to_owned(),
            ),
            (
                "channel.pair",
                format!(r#"{{"platform":"telegram","bot":"thr_{ID}"}}"#),
            ),
        ] {
            let (_, op, _) = operations
                .iter()
                .find(|(_, op, _)| op.name == name)
                .unwrap();
            let mut on = BTreeSet::new();
            for surface in &mut offering(home, host, op) {
                let came = surface.call(&made(name, &args));
                let malformed = ["invalid_argument", "shaped", "arguments_malformed"];
                assert!(is_refused_with(&came, malformed), "{args}: {came:?}");
                on.insert(surface.name());
            }
            assert!(
                on.contains("HTTP") && on.contains("/sync"),
                "{name}: {on:?}"
            );
        }
        assert_eq!(home.heard(), []);
        // The same thread, whose id is one, is another matter.
        let shared = format!(r#"{{"thread":"sth_{ID}","body":"Hi"}}"#);
        assert!(
            home.call(Caller::Channel, &made("message.send", &shared))
                .is_ok()
        );
    });
    served.unwrap();
}

/// Each stream's subjects are read or refused as they say, and its items come
/// at their least and their most, as far as a frame holds one.
#[test]
fn every_stream_opens_in_process_and_over_the_socket_alike() {
    for suite in Suite::both() {
        let home = &suite.home;
        let served = home.while_served(|host| {
            let mut kernel = Kernel::connects(host, As::Person);
            assert!(matches!(kernel.frame(), FromHome::Ready(_)));
            let (mut id, mut opened) = (0, 0);
            for family in home.families() {
                let file = suite.examples(&family.name);
                for stream in &family.streams {
                    let examples = &file["streams"][&stream.name];
                    // Whoever is on its plane and is let in.
                    let reader = match (is_open_to_a_kernel(stream), stream.planes[0].as_str()) {
                        (true, _) => Caller::Person,
                        (false, "external") => Caller::Channel,
                        (false, "run") => Caller::Run,
                        _ => Caller::Turn,
                    };
                    for case in examples["subjects"].as_array().unwrap() {
                        let why = format!("{}: {}", stream.name, case["why"]);
                        let subject = spelled(&case["args"]).to_string();
                        let own = home.open(reader, &stream.name, &subject);
                        id += 1;
                        kernel.says(&FromKernel::Sub(Sub::of(
                            id,
                            stream.name.clone(),
                            RawValue::from_string(subject).unwrap(),
                            Some(Place(0)),
                            Some(8),
                        )));
                        let is_refused = case["expect"] == "refused";
                        if is_refused {
                            let refused = own.unwrap_err();
                            let met = (&*refused.class, &*refused.stage);
                            assert_eq!(met, ("invalid_argument", "shaped"), "{why}");
                        } else {
                            assert_eq!(own, Ok(&*stream.lane), "{why}");
                            opened += 1;
                        }
                        if is_refused || !is_open_to_a_kernel(stream) {
                            let FromHome::End(end) = kernel.frame() else {
                                panic!("{why}: it opened")
                            };
                            assert_eq!((end.id, &*end.reason), (id, "refused"), "{why}");
                            continue;
                        }
                        let mut seq = 0;
                        for size in ["least", "most"] {
                            let declared = spelled(&examples["items"][size]).to_string();
                            // One that no frame holds is never sent.
                            if !fits(&declared) {
                                continue;
                            }
                            let FromHome::Ev(ev) = kernel.frame() else {
                                panic!("{why}: no item")
                            };
                            seq += 1;
                            assert_eq!((ev.id, ev.seq), (id, seq), "{why}");
                            assert_eq!(ev.data.get(), declared, "{why}");
                        }
                        kernel.says(&FromKernel::Unsub(Unsub::of(id)));
                    }
                }
            }
            assert!(opened >= 4, "{}: {opened}", suite.name);
        });
        served.unwrap();
    }
}

/// `schema` with each document in it said to be an object, which is all of
/// one that JSON Schema has a word for.
fn with_documents(schema: &Value) -> Value {
    match schema {
        Value::Object(members) if members.contains_key("x-document") => json!({ "type": "object" }),
        Value::Object(members) => {
            let members = members.iter();
            let read = members.map(|(name, held)| (name.clone(), with_documents(held)));
            read.collect()
        }
        Value::Array(items) => items.iter().map(with_documents).collect(),
        _ => schema.clone(),
    }
}

/// Each call and each subject among the examples is taken or refused by its
/// own schema as it says it is. What a schema passes and the home refuses is
/// what no schema says: a text that is none of its type's, and a document
/// that is too long.
#[test]
fn every_call_is_taken_or_refused_as_its_owner_declared_it() {
    let (mut taken, mut refused, mut said_by_none) = (0, 0, 0);
    for suite in Suite::both() {
        let written = suite.written.iter();
        let written = written.map(|(family, file)| (family.as_str(), with_documents(file)));
        let written: BTreeMap<&str, Value> = written.collect();
        let mut hold = |family: &str, declared: &Value, cases: &Value, by_hand: &[Case]| {
            let schema = schema_of(&written[family], declared);
            for case in cases.as_array().unwrap() {
                let why = case["why"].as_str().unwrap();
                let is_taken = schema.is_valid(&spelled(&case["args"]));
                if case["expect"] == "accepted" {
                    assert!(is_taken, "{family}: {why}");
                    taken += 1;
                } else if is_taken {
                    let by_hand = by_hand.iter().any(|case| case.why == why);
                    let is_said_by_none = why.ends_with("a member given its most");
                    assert!(by_hand || is_said_by_none, "{family}: {why}");
                    said_by_none += 1;
                } else {
                    refused += 1;
                }
            }
        };
        for (family, op, examples) in suite.operations() {
            let declared = &written[&*family.name]["operations"][&op.name]["args"];
            // The catalog names the content rule alongside the argument object.
            // The emitted schema holds their combined constraints.
            let with_content = op
                .args
                .message_content
                .as_ref()
                .map(|_| arguments(family, op));
            let declared = with_content.as_ref().unwrap_or(declared);
            hold(&family.name, declared, &examples["calls"], &op.cases);
        }
        for (stream, examples) in suite.streams() {
            let family = stream.name.split('.').next().unwrap();
            let declared = &written[family]["streams"][&stream.name]["subject"];
            hold(family, declared, &examples["subjects"], &stream.cases);
        }
    }
    assert!(
        taken > 200 && refused > 500 && said_by_none > 0,
        "{taken}, {refused} and {said_by_none}"
    );
}

/// The places of `kind` that a caller may fill, each by the names that lead
/// to it. What is within itself is followed once.
fn places<'f>(
    family: &'f Family,
    kind: &'f Type,
    at: &str,
    within: &[&'f str],
) -> BTreeSet<String> {
    let mut within = within.to_vec();
    if let Type::Ref(name) = kind {
        if within.contains(&name.as_str()) {
            return BTreeSet::new();
        }
        within.push(name);
    }
    let members: Vec<(&str, &Type)> = match family.resolved(kind) {
        Type::Object(object) => {
            let fields = object.fields.iter();
            fields.map(|it| (it.name.as_str(), &it.kind)).collect()
        }
        Type::OneOf(cases) => cases.iter().map(|(name, held)| (&**name, held)).collect(),
        Type::List { items, .. } => return places(family, items, at, &within),
        _ => Vec::new(),
    };
    let mut found = BTreeSet::new();
    for (name, held) in members {
        let at = format!("{at}.{name}");
        found.extend(places(family, held, &at, &within));
        found.insert(at);
    }
    found
}

/// The places that `value` fills.
fn filled(value: &Value, at: &str, found: &mut BTreeSet<String>) {
    match value {
        Value::Object(members) => {
            for (name, held) in members {
                let at = format!("{at}.{name}");
                filled(held, &at, found);
                found.insert(at);
            }
        }
        Value::Array(items) => items.iter().for_each(|held| filled(held, at, found)),
        _ => {}
    }
}

/// Whatever a caller may say, at each place where they may say it, is said in
/// an example that is accepted: also where a shape is met a second time.
#[test]
fn whatever_a_call_may_have_is_accepted_somewhere() {
    let suite = Suite::catalog();
    let mut missing = Vec::new();
    for (family, op, examples) in suite.operations() {
        let mut found = BTreeSet::new();
        let calls = examples["calls"].as_array().unwrap().iter();
        for case in calls.filter(|case| case["expect"] == "accepted") {
            filled(&spelled(&case["args"]), "", &mut found);
        }
        let args = Type::Object(op.args.clone());
        let all = places(family, &args, "", &[]);
        let all = all.difference(&found);
        missing.extend(all.map(|at| format!("{}{at}", op.name)));
    }
    assert!(missing.is_empty(), "{missing:#?}");
}

/// What comes to a door and is no call of it.
#[test]
fn a_door_answers_what_is_no_call_too() {
    let suite = Suite::catalog();
    let served = suite.home.while_served(|host| {
        let mut http = Http::connects(host);
        let json = ("content-type", "application/json");
        let call = "POST /api/v2/call/thread.stop";
        let evil = ("origin", "http://evil.example");
        let card = "card_01a09fee-045b-770b-b745-a62792bb8798";
        let (signed, keyed) = (("cyfr-confirmation", card), ("idempotency-key", "k1"));
        let unread = (400, "body_unreadable");
        let elsewhere = (403, "another_origin");
        for (why, who, line, headers, body, (status, reason)) in [
            (
                "nothing there",
                As::Channel,
                "GET /nothing",
                vec![],
                "",
                (404, "not_found"),
            ),
            (
                "another verb",
                As::Channel,
                "GET /api/v2/call/thread.stop",
                vec![],
                "",
                (405, "not_found"),
            ),
            (
                "no socket asked for",
                As::Person,
                "GET /sync",
                vec![],
                "",
                (426, "not_found"),
            ),
            (
                "another type",
                As::Channel,
                call,
                vec![("content-type", "text/plain")],
                "{}",
                unread,
            ),
            ("no JSON", As::Channel, call, vec![json], "{", unread),
            (
                "another page",
                As::Channel,
                call,
                vec![json, evil],
                "{}",
                elsewhere,
            ),
            (
                "a cookie from no page",
                As::Nobody,
                call,
                vec![json, ("cookie", "cyfr_session=one")],
                "{}",
                elsewhere,
            ),
            (
                "a card that is none",
                As::Person,
                call,
                vec![json, ("cyfr-confirmation", "yes")],
                "{}",
                unread,
            ),
            (
                "a card's id cut short",
                As::Person,
                call,
                vec![json, ("cyfr-confirmation", &card[..40])],
                "{}",
                unread,
            ),
            (
                "no card in its header",
                As::Person,
                call,
                vec![json, ("cyfr-confirmation", "")],
                "{}",
                unread,
            ),
            (
                "two cards",
                As::Person,
                call,
                vec![json, signed, signed],
                "{}",
                unread,
            ),
            (
                "two keys",
                As::Person,
                call,
                vec![json, keyed, keyed],
                "{}",
                unread,
            ),
        ] {
            let answered = http.asks(who, line, &headers, body);
            assert_eq!(answered.status, status, "{why}");
            let said = rejection(&serde_json::from_str(&answered.body).unwrap());
            assert_eq!((&*said.stage, &*said.reason), ("surface", reason), "{why}");
        }
        assert_eq!(suite.home.heard(), []);
    });
    served.unwrap();
}

/// A rejection is one of `rejection.json`.
#[test]
fn a_rejection_is_the_one_every_surface_writes() {
    let vectors = read("contracts/vectors/rejection.json");
    let classes: Vec<&str> = CLASSES.iter().map(|(class, _)| *class).collect();
    assert_eq!(vectors["classes"], json!(classes));
    assert_eq!(vectors["stages"], json!(STAGES));
    let raw = |value: &Value| RawValue::from_string(value.to_string()).unwrap();
    for case in vectors["rejections"].as_array().unwrap() {
        let read = Rejection::read(&raw(&case["rejection"])).expect("a rejection");
        assert_eq!(json!(read), case["rejection"]);
        assert_eq!(json!(read.card), case["card"]);
    }
    let confirm = &vectors["confirm"];
    let card = confirm["card"].as_str().unwrap().to_owned();
    assert_eq!(json!(Rejection::confirm(card)), confirm["rejection"]);
    for case in vectors["refused"].as_array().unwrap() {
        assert!(
            Rejection::read(&raw(&case["rejection"])).is_none(),
            "{}",
            case["why"]
        );
    }
    for case in vectors["calls"].as_array().unwrap() {
        let frame = case["frame"].as_str().unwrap();
        assert_eq!(FromKernel::read(frame).expect("a call").write(), frame);
    }
}
