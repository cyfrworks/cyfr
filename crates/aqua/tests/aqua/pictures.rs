// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A picture a turn looks at, among its person's own files: what the turn
//! keeps of it, and how a model and a program are shown it.

use std::sync::{Arc, Mutex};

use aqua_core::Picture;
use opus::ops::{FileDelete, FileDeleteAnswer, FileHandlers, FileWrite, FileWriteAnswer, RunStart};
use opus::testkit::Scripted;
use opus::{RunEnd, RunState};
use prima::b64;
use prima::digest::Digest;
use prima::model::{CHAT, DESCRIBE};
use prima::task::{BoxFuture, Exit};
use prima::{
    Class, Operation as _, Reason, Refusal, Revision, ScopeId, ScopeSet, ThreadId, TurnId,
};
use sanctum::testing::{self, athanor_of, people, person};
use serde_json::{Value, json};

use super::program::thinking;
use super::turns::{Home, Meanwhile, calls, ended, home, me, raw, says, turn, until_it_waits};

const PATH: &str = "data/cad/preview.png";

/// A picture by its header, whose every other byte is `fill`.
fn png(fill: u8, bytes: usize) -> Vec<u8> {
    let mut png = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
    png.extend(640_u32.to_be_bytes());
    png.extend(480_u32.to_be_bytes());
    png.resize(bytes, fill);
    png
}

/// `me` writes `bytes` at `path`, and answers which revision it is at.
async fn writes(opus: &opus::Opus, sanctum: &sanctum::Sanctum, path: &str, bytes: &[u8]) -> u64 {
    let content = json!({ "base64": b64::encode(bytes) });
    let args = json!({ "path": path, "content": content });
    let call = raw(&args, &format!("w-{}", Digest::of(bytes)));
    let call = sanctum.gate().admit::<FileWrite>(&person(me()), call).await;
    match FileHandlers::write(opus, call.unwrap()).await.unwrap() {
        FileWriteAnswer::Written { revision, .. } => revision,
        other => panic!("{other:?}"),
    }
}

async fn draws(home: &Home, path: &str, bytes: &[u8]) -> u64 {
    writes(&home.opus, &home.sanctum, path, bytes).await
}

fn looks_at(path: &str) -> Result<RunState, Refusal> {
    ended(&calls("file-look", &json!({ "path": path }).to_string()))
}

/// What a reagent says that takes files of `kinds`.
fn described(kinds: &[&str]) -> Value {
    json!({ "ok": {
        "provider": "p", "tools": true, "provider-tools": [], "media-types": kinds,
        "streaming": true,
    }})
}

fn takes(kinds: &[&str]) -> Result<RunState, Refusal> {
    ended(&described(kinds))
}

/// A home whose person has a picture, which their turn looks at.
async fn home_of(script: Scripted) -> (Home, Vec<u8>, u64) {
    let home = home(script);
    home.looks();
    let bytes = png(1, 900);
    let revision = draws(&home, PATH, &bytes).await;
    (home, bytes, revision)
}

/// What the brain that was asked last was told, a message at a time.
fn told(home: &Home) -> Vec<Value> {
    let mut asked = home.asked_for(CHAT).pop().unwrap();
    serde_json::from_value(asked["request"]["messages"].take()).unwrap()
}

/// Every picture among `messages`, as its kind and its bytes.
fn images(messages: &[Value]) -> Vec<(String, Vec<u8>)> {
    let blocks = messages
        .iter()
        .flat_map(|it| it["content"].as_array().unwrap());
    let images = blocks.filter_map(|block| block.get("image"));
    images
        .map(|image| {
            let data = b64::decode(image["data"].as_str().unwrap()).unwrap();
            (image["media-type"].as_str().unwrap().to_owned(), data)
        })
        .collect()
}

/// What the calls among `messages` came to, as a model is told it.
fn results(messages: &[Value]) -> Vec<String> {
    let blocks = messages
        .iter()
        .flat_map(|it| it["content"].as_array().unwrap());
    let results = blocks.filter_map(|block| block.get("tool-result"));
    results
        .map(|it| it["content"].as_str().unwrap().to_owned())
        .collect()
}

/// The pictures the steps of `turn` looked at, and its state as it is kept.
async fn kept(home: &Home, turn: TurnId) -> (Vec<Picture>, String) {
    use arca::Tx as _;
    let kept = home.sanctum.store().read(move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(me()));
        aqua::testkit::pictures(&tx.read_athanor(&grant), turn)
    });
    kept.await.unwrap()
}

async fn last(home: &Home, thread: ThreadId) -> String {
    home.read(me(), thread).await.pop().unwrap().1
}

/// The turn keeps where the picture is and which it was, and none of its
/// bytes. They are read as its brain is asked, and stand behind the result
/// in a message of their own that names the call.
#[tokio::test]
async fn a_picture_is_kept_by_where_it_is_and_shown_as_the_brain_is_asked() {
    let script = Scripted::default()
        .then(looks_at(PATH))
        .then(takes(&["image/png"]))
        .then(ended(&says("A bracket.")));
    let (home, bytes, revision) = home_of(script).await;
    let thread = home.say("k1", "What does it look like?").await;
    let id = turn(&home, thread).await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");

    let looked = Picture {
        path: PATH.to_owned(),
        revision: Revision(revision),
        hash: Digest::of(&bytes),
        media_type: "image/png".to_owned(),
    };
    let (pictures, state) = kept(&home, id).await;
    assert_eq!(pictures, [looked]);
    assert!(state.contains(PATH));
    assert!(!state.contains(&b64::encode(&bytes)[..64]), "{state}");

    let told = told(&home);
    assert_eq!(images(&told), [("image/png".to_owned(), bytes)]);
    let result = results(&told).remove(0);
    let (answer, says) = result.split_once("\n\n").unwrap();
    let answer: Value = serde_json::from_str(answer).unwrap();
    assert_eq!(answer["picture"]["width"], 640);
    assert!(says.contains("shown the picture itself"), "{says}");
    let shown = told.last().unwrap();
    assert_eq!(shown["role"], "user");
    let words = shown["content"][0]["text"].as_str().unwrap();
    assert!(words.contains("your call c1 (file-look)"), "{words}");
    // Its reagent was asked what it takes, of no model, under a key of the
    // step's own.
    assert_eq!(home.asked_for(DESCRIBE), [json!({})]);
    let written = home.decisions.written();
    let runs = written
        .iter()
        .filter(|it| it.named == RunStart::NAME.as_str());
    let keys: Vec<_> = runs
        .map(|it| {
            it.idem
                .as_deref()
                .unwrap()
                .split_once(':')
                .unwrap()
                .1
                .to_owned()
        })
        .collect();
    assert_eq!(keys, ["1", "3:describe", "3"]);
}

/// What `file.look` answers of `bytes` at `revision`.
fn answered(revision: u64, bytes: &[u8]) -> Value {
    json!({ "picture": {
        "revision": revision, "blob": Digest::of(bytes).to_string(),
        "media_type": "image/png", "size": bytes.len(), "width": 640, "height": 480,
    }})
}

/// What the file drew on is read by the turn with the answer, before any of
/// the picture is shown, and so by all it says after.
#[tokio::test]
async fn what_a_picture_was_made_from_is_read_by_the_turn_that_looks_at_it() {
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    for from_elsewhere in [true, false] {
        let script = Scripted::default()
            .then(looks_at(PATH))
            .then(takes(&["image/png"]))
            .then(ended(&says("A bracket.")));
        let home = home(script);
        let bytes = png(1, 900);
        let revision = draws(&home, PATH, &bytes).await;
        let answer = answered(revision, &bytes);
        let own = ScopeId::Athanor(athanor_of(me()));
        let mut read = ScopeSet::from_iter([own]);
        if from_elsewhere {
            read.insert(lent);
        }
        home.tool_says(&answer, read.clone());
        let thread = home.say("k1", "Look").await;
        let id = turn(&home, thread).await;
        home.carry().await;
        // It was shown, and what was said of it was written from all that.
        assert_eq!(images(&told(&home)).len(), 1);
        assert_eq!(home.drew(id).await, read);
        use arca::Tx as _;
        let said = home.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(me()));
            let thread = prima::ThreadRef::Own(thread);
            aqua::testkit::sources(&tx.read_athanor(&grant), thread)
        });
        assert_eq!(said.await.unwrap().last(), Some(&read));
    }
}

/// One picture is shown at a time, the newest. The older is named where it
/// was looked at. The reagent is asked once what it takes.
#[tokio::test]
async fn only_the_newest_picture_of_a_turn_is_shown_and_the_older_is_named() {
    const NEXT: &str = "data/cad/next.png";
    let script = Scripted::default()
        .then(looks_at(PATH))
        .then(takes(&["image/png"]))
        .then(looks_at(NEXT))
        .then(ended(&says("Better.")));
    let (home, _, revision) = home_of(script).await;
    let newer = png(2, 1_200);
    draws(&home, NEXT, &newer).await;
    let thread = home.say("k1", "Compare them").await;
    let id = turn(&home, thread).await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    let told = told(&home);
    assert_eq!(images(&told), [("image/png".to_owned(), newer)]);
    let results = results(&told);
    let named = format!("\"{PATH}\" at revision {revision}, is not shown here");
    assert!(results[0].contains(&named), "{}", results[0]);
    assert!(results[1].contains("shown the picture itself"));
    assert_eq!(home.asked_for(DESCRIBE).len(), 1);
    assert_eq!(kept(&home, id).await.0.len(), 2);
}

/// A model that takes none of the picture's kind is told so in the result,
/// and nothing is shown in its place. So is one whose reagent does not say.
#[tokio::test]
async fn a_model_that_does_not_say_it_takes_a_picture_is_told_that_it_sees_none() {
    const WHY: Refusal = Refusal::new(Class::Unavailable, Reason::new("test"), "Not now.");
    let declined = json!({ "err": { "kind": "provider-error", "message": "sk-secret" } });
    for (answer, sees) in [
        (takes(&["image/webp", "image/png"]), true),
        (takes(&["image/webp"]), false),
        (takes(&[]), false),
        (ended(&declined), false),
        (ended(&json!({ "ok": {} })), false),
        (Ok(RunState::Ended(RunEnd::Failed(WHY))), false),
        (Err(WHY), false),
    ] {
        let script = Scripted::default()
            .then(looks_at(PATH))
            .then(answer)
            .then(ended(&says("I see.")));
        let (home, ..) = home_of(script).await;
        let thread = home.say("k1", "Look").await;
        home.carry().await;
        assert_eq!(last(&home, thread).await, "Answered");
        let told = told(&home);
        assert_eq!(images(&told).len(), usize::from(sees));
        let result = results(&told).remove(0);
        let says = "nothing says that what you think with takes image/png";
        assert_eq!(result.contains(says), !sees, "{result}");
        assert_eq!(told.last().unwrap()["role"] == "user", sees);
        assert!(!result.contains("sk-secret"));
    }
}

/// Whether a model is shown a picture follows from what its reagent says it
/// takes, or that it says nothing. Whatever that was read from, the turn has
/// read before the model is asked, and so has the run that asks it, whoever
/// carries the turn by then.
#[tokio::test]
async fn what_says_whether_a_picture_is_shown_is_read_before_the_model_is_asked() {
    let studio = ScopeId::Shared(prima::SharedThreadId::mint(1, [9; 10]));
    let read = ScopeSet::from_iter([ScopeId::Athanor(athanor_of(me())), studio]);
    for says_so in [
        takes(&["image/png"]),
        takes(&[]),
        ended(&json!({ "ok": {} })),
    ] {
        let script = Scripted::default()
            .then(looks_at(PATH))
            .then_having_read(says_so, ScopeSet::from_iter([studio]))
            .then(Ok(RunState::Running));
        let (home, ..) = home_of(script).await;
        testing::resident(&home.sanctum, me()).await;
        let thread = home.say("k1", "Look").await;
        let id = turn(&home, thread).await;
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        let asked = home.runs.started().pop().unwrap();
        assert_eq!(asked.function, CHAT);
        assert_eq!(home.runs.view(asked.run).unwrap().read_scopes, read);
        assert_eq!(home.drawn(id, 1).await, read);

        drop(carried);
        aqua::testkit::recovers(&home.aqua).await;
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        home.answers(2, &says("A bracket.")).await;
        assert_eq!(carried.await, Exit::Done);
        assert_eq!(home.drew(id).await, read);
    }
}

/// `me` does `what` to the picture once it was looked at, before it is read.
fn meanwhile(home: &Home, what: &'static str) -> Meanwhile {
    let (opus, sanctum) = (home.opus.clone(), home.sanctum.clone());
    Box::new(move || {
        Box::pin(async move {
            match what {
                "is written again" => {
                    writes(&opus, &sanctum, PATH, &png(3, 700)).await;
                }
                "is gone" => {
                    let args = raw(&json!({ "path": PATH }), "d1");
                    let me = person(me());
                    let call = sanctum.gate().admit::<FileDelete>(&me, args).await;
                    let gone = FileHandlers::delete(&*opus, call.unwrap()).await;
                    assert!(matches!(gone, Ok(FileDeleteAnswer::Deleted { files: 1 })));
                }
                "stays" => {}
                other => panic!("{other}"),
            }
        })
    })
}

/// A file that is another by the time it would be shown, or is gone, is said
/// to be so. What came in its place is not shown for it, and the turn goes
/// on.
#[tokio::test]
async fn a_picture_that_changed_or_went_since_is_said_and_nothing_is_shown_for_it() {
    for what in ["is written again", "is gone", "stays"] {
        let script = Scripted::default()
            .then(looks_at(PATH))
            .then(takes(&["image/png"]))
            .then(ended(&says("I see.")));
        let (home, bytes, _) = home_of(script).await;
        // The second run that starts is the one that says what is taken.
        home.before([None, Some(meanwhile(&home, what))]);
        let thread = home.say("k1", "Look").await;
        home.carry().await;
        assert_eq!(last(&home, thread).await, "Answered", "{what}");
        let told = told(&home);
        let shown: Vec<_> = images(&told).into_iter().map(|(_, bytes)| bytes).collect();
        let result = results(&told).remove(0);
        let is_gone = result.contains("the file is another by now, or is gone");
        if what == "stays" {
            assert_eq!((shown, is_gone), (vec![bytes], false));
        } else {
            assert_eq!((shown, is_gone), (Vec::new(), true), "{what}");
        }
    }
}

/// That the file is another by now is said of the one that is there: the turn
/// has read what that was written from before the model is told, and so has
/// the run that tells it. Of a file that is gone there is nothing to read.
#[tokio::test]
async fn a_picture_that_is_another_by_now_is_read_from_what_that_was_written_from() {
    let studio = ScopeId::Shared(prima::SharedThreadId::mint(1, [9; 10]));
    let own = ScopeId::Athanor(athanor_of(me()));
    for (is_gone, read) in [(false, vec![own, studio]), (true, vec![own])] {
        let script = Scripted::default()
            .then(looks_at(PATH))
            .then(takes(&["image/png"]))
            .then(Ok(RunState::Running));
        let (home, ..) = home_of(script).await;
        let opus = home.opus.clone();
        let another: Meanwhile = Box::new(move || {
            Box::pin(async move {
                let (from, bytes) = (ScopeSet::from_iter([studio]), png(3, 700));
                opus::testkit::writes_from(&opus, me(), PATH, &bytes, from).await;
            })
        });
        let what = if is_gone {
            meanwhile(&home, "is gone")
        } else {
            another
        };
        home.before([None, Some(what)]);
        let thread = home.say("k1", "Look").await;
        let id = turn(&home, thread).await;
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        let read = ScopeSet::from_iter(read);
        assert_eq!(home.drawn(id, 1).await, read);
        let asked = home.runs.started().pop().unwrap();
        assert_eq!(asked.function, CHAT);
        assert_eq!(home.runs.view(asked.run).unwrap().read_scopes, read);
        home.answers(2, &says("I see.")).await;
        assert_eq!(carried.await, Exit::Done);
        assert_eq!(home.drew(id).await, read);
    }
}

/// Only the very bytes that were looked at are shown. Others at the same
/// place and the same revision are another picture.
#[tokio::test]
async fn other_bytes_than_were_looked_at_are_not_shown_for_them() {
    let (looked, there) = (png(4, 900), png(1, 900));
    for (of, shows) in [(&there, true), (&looked, false)] {
        let script = Scripted::default()
            .then(looks_at(PATH))
            .then(takes(&["image/png"]))
            .then(ended(&says("I see.")));
        let home = home(script);
        let revision = draws(&home, PATH, &there).await;
        home.tool_says(&answered(revision, of), ScopeSet::new());
        home.say("k1", "Look").await;
        home.carry().await;
        let told = told(&home);
        assert_eq!(images(&told).len(), usize::from(shows));
        assert_eq!(results(&told)[0].contains("or is gone"), !shows);
    }
}

/// Her stop ends the run that asks what the reagent takes as it ends any
/// other of the turn's, whether or not anybody was told which that is. One
/// that comes after it was answered finds the turn at its brain.
#[tokio::test]
async fn a_stop_ends_the_run_that_asks_what_a_model_takes() {
    for quicker in [true, false] {
        let script = Scripted::default()
            .then(looks_at(PATH))
            .then(Ok(RunState::Running));
        let (home, ..) = home_of(script).await;
        let home = Arc::new(home);
        let thread = home.say("k1", "Look").await;
        if quicker {
            // Before Opus's answer has reached whoever carries the turn.
            let stops = home.clone();
            let stop: Meanwhile = Box::new(move || {
                Box::pin(async move {
                    stops.stop(me(), thread).await.unwrap();
                })
            });
            home.meanwhile([None, Some(stop)]);
        }
        let mut carried = home.carried().unwrap();
        let left = until_it_waits(&mut carried).await;
        if quicker {
            assert_eq!(left, Some(Exit::Done));
        } else {
            assert_eq!(left, None);
            home.stop(me(), thread).await.unwrap();
            assert_eq!(carried.await, Exit::Done);
        }
        assert_eq!(last(&home, thread).await, "Stopped");
        let started = home.runs.started();
        assert_eq!(started.len(), 2);
        let asked = home.runs.view(started[1].run).unwrap();
        assert_eq!(asked.function, DESCRIBE);
        assert_eq!(asked.state, RunState::Ended(RunEnd::Stopped));
    }
}

/// The home is closed as the reagent is being asked. The one that opens asks
/// under the same key, and finds what was asked: nothing is started twice.
#[tokio::test]
async fn a_home_closed_as_a_reagent_was_asked_what_it_takes_finds_that_again() {
    let script = Scripted::default()
        .then(looks_at(PATH))
        .then(Ok(RunState::Running))
        .then(ended(&says("A bracket.")));
    let (home, bytes, _) = home_of(script).await;
    testing::resident(&home.sanctum, me()).await;
    let thread = home.say("k1", "Look").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    drop(carried);
    aqua::testkit::recovers(&home.aqua).await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    home.answers(1, &described(&["image/png"])).await;
    assert_eq!(carried.await, Exit::Done);
    assert_eq!(last(&home, thread).await, "Answered");
    assert_eq!(images(&told(&home)), [("image/png".to_owned(), bytes)]);
    assert_eq!(home.runs.started().len(), 3);
}

/// How a scripted program takes a picture it is shown while its call is out.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Takes {
    AtOnce,
    /// Once its turn is over, as one that is told nothing in the middle of
    /// it.
    Later,
    /// Not at all.
    Never,
    /// It does not say.
    Unsaid,
}

/// A driver whose program looks at the picture at each of `paths` in turn,
/// and says then what it was told of each.
fn sees(
    paths: &'static [&'static str],
    takes: Takes,
) -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    #[derive(Default)]
    struct Driven {
        /// The picture that waits for its turn to end.
        waits: Option<Value>,
        /// How many it has asked for.
        asked: usize,
        /// The posts that no turn of its own has answered.
        open: Vec<Value>,
    }
    let driven = Mutex::new(Driven::default());
    move |told| {
        let mut driven = driven.lock().unwrap();
        let accepted = json!({ "t": "accepted", "id": told["id"] });
        let asks = |nth: usize| {
            json!({ "t": "ask", "ask": format!("k{nth}"), "name": "file-look",
                "arguments": { "path": paths[nth] } })
        };
        let rests = |open: Vec<Value>, says: &str| {
            [
                json!({ "t": "said", "message": says, "text": says }),
                json!({ "t": "idle", "answered": open, "stop": "end_turn" }),
            ]
        };
        match told["t"].as_str() {
            Some("post") => {
                let is_picture = told["content"][1]["type"] == "image";
                if is_picture && driven.asked > 0 && driven.waits.as_ref() != Some(&told["id"]) {
                    match takes {
                        Takes::AtOnce => {}
                        Takes::Later => {
                            driven.waits = Some(told["id"].clone());
                            return Some(vec![json!({ "t": "later", "id": told["id"] })]);
                        }
                        Takes::Never => {
                            return Some(vec![json!({ "t": "refused", "id": told["id"],
                                "reason": "It takes no pictures." })]);
                        }
                        Takes::Unsaid => {
                            return Some(vec![json!({ "t": "refused", "id": told["id"],
                                "reason": "It did not say.", "why": "uncertain" })]);
                        }
                    }
                    driven.open.push(told["id"].clone());
                    return Some(vec![accepted]);
                }
                driven.open.push(told["id"].clone());
                if driven.waits.take().is_some() {
                    let mut lines = vec![accepted];
                    lines.extend(rests(std::mem::take(&mut driven.open), "Now I see it."));
                    return Some(lines);
                }
                driven.asked = 1;
                Some(vec![accepted, asks(0)])
            }
            Some("answer") if driven.asked < paths.len() => {
                driven.asked += 1;
                Some(vec![accepted, asks(driven.asked - 1)])
            }
            Some("answer") => {
                let mut lines = vec![accepted];
                lines.extend(rests(std::mem::take(&mut driven.open), "A bracket."));
                Some(lines)
            }
            _ => None,
        }
    }
}

/// The posts `heard` that show a picture, as their words and its bytes.
fn shown(heard: &[Value]) -> Vec<(String, Vec<u8>)> {
    let shows = heard.iter().filter_map(|post| {
        let blocks = post["content"].as_array()?;
        let image = blocks.iter().find(|it| it["type"] == "image")?;
        assert_eq!(image["media_type"], "image/png");
        let words = blocks[blocks.len() - 2]["text"].as_str()?;
        let data = b64::decode(image["data"].as_str()?)?;
        Some((words.to_owned(), data))
    });
    shows.collect()
}

/// A program is told what its call came to as an answer, which is words
/// alone, and is given the picture in a post of its own just before. The
/// turn is answered once that post is.
#[tokio::test]
async fn a_program_is_shown_a_picture_beside_the_answer_to_its_call() {
    let (home, program, _service) = thinking(sees(&[PATH], Takes::AtOnce)).await;
    home.looks();
    let bytes = png(1, 900);
    draws(&home, PATH, &bytes).await;
    let thread = home.say("k1", "What does it look like?").await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, said)| said.as_str()).collect();
    assert_eq!(said[1..], ["aqua: A bracket.", "Answered"]);

    let posts = program.heard("post");
    assert_eq!(posts.len(), 2);
    let [(words, data)] = &shown(&posts)[..] else {
        panic!("one picture")
    };
    assert!(words.contains("your call k0 (file-look)"), "{words}");
    assert_eq!(data, &bytes);
    assert_eq!(posts[1]["content"].as_array().unwrap().len(), 2);
    let answer = &program.heard("answer")[0];
    let content = answer["content"].as_str().unwrap();
    assert!(content.contains("shown the picture itself"), "{content}");
    let order: Vec<_> = program.told().iter().map(|it| it["t"].clone()).collect();
    assert_eq!(order, ["start", "work", "post", "post", "answer"]);
}

/// One that takes nothing in the middle of its turn is told that the picture
/// comes once it ends that, and is given it then. What it says before is how
/// its answer begins, and is not taken for all of it.
#[tokio::test]
async fn a_program_that_takes_a_picture_later_has_answered_once_it_saw_it() {
    let (home, program, _service) = thinking(sees(&[PATH], Takes::Later)).await;
    home.looks();
    let bytes = png(1, 900);
    draws(&home, PATH, &bytes).await;
    let thread = home.say("k1", "What does it look like?").await;
    home.carry().await;
    let answer = &program.heard("answer")[0];
    let content = answer["content"].as_str().unwrap();
    assert!(content.contains("once you end the turn"), "{content}");
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, said)| said.as_str()).collect();
    assert_eq!(said[1..], ["aqua: A bracket.\n\nNow I see it.", "Answered"]);
    // It is the same post both times.
    let posts = program.heard("post");
    assert_eq!(posts.len(), 3);
    assert_eq!(posts[1], posts[2]);
    assert_eq!(shown(&posts[1..2])[0].1, bytes);
    // And it rests for the thread's next turn as any other does.
    home.say("k2", "Thanks").await;
    assert_eq!(program.heard("start").len(), 1);
}

/// While one picture waits for its turn to end, a program is given no other,
/// and the answer to its call says so.
#[tokio::test]
async fn a_program_is_given_no_picture_past_one_that_waits() {
    const NEXT: &str = "data/cad/next.png";
    for (takes, behind) in [(Takes::Later, true), (Takes::AtOnce, false)] {
        let (home, program, _service) = thinking(sees(&[PATH, NEXT], takes)).await;
        home.looks();
        draws(&home, PATH, &png(1, 900)).await;
        draws(&home, NEXT, &png(2, 900)).await;
        let thread = home.say("k1", "Compare them").await;
        home.carry().await;
        assert_eq!(last(&home, thread).await, "Answered", "{takes:?}");
        let answers = program.heard("answer");
        let second = answers[1]["content"].as_str().unwrap();
        assert_eq!(second.contains("still to be shown"), behind, "{second}");
        let mut pictures = shown(&program.heard("post"));
        pictures.dedup();
        assert_eq!(pictures.len(), if behind { 1 } else { 2 });
    }
}

/// A program that does not take the picture is told so in its answer, and
/// one nobody knows of is told that. Neither is waited for: its answer is the
/// turn's.
#[tokio::test]
async fn a_program_that_takes_no_picture_is_told_so_and_answers_all_the_same() {
    for (takes, says) in [
        (Takes::Never, "You do not see this picture"),
        (
            Takes::Unsaid,
            "not known whether you are shown this picture",
        ),
    ] {
        let (home, program, _service) = thinking(sees(&[PATH], takes)).await;
        home.looks();
        draws(&home, PATH, &png(1, 900)).await;
        let thread = home.say("k1", "Look").await;
        home.carry().await;
        let answer = &program.heard("answer")[0];
        let content = answer["content"].as_str().unwrap();
        assert!(content.contains(says), "{takes:?}: {content}");
        let read = home.read(me(), thread).await;
        assert_eq!(read[1].1, "aqua: A bracket.", "{takes:?}");
    }
}

/// A picture that went before a program could be given it is said to be gone
/// in the answer, and nothing is posted for it.
#[tokio::test]
async fn a_program_is_told_of_a_picture_that_went_before_it_was_shown() {
    let (home, program, _service) = thinking(sees(&[PATH], Takes::AtOnce)).await;
    home.looks();
    draws(&home, PATH, &png(1, 900)).await;
    // Once it was looked at, and before the turn hears that.
    home.before_the_answer(meanwhile(&home, "is gone"));
    let thread = home.say("k1", "Look").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    assert_eq!(program.heard("post").len(), 1);
    let answer = &program.heard("answer")[0];
    let content = answer["content"].as_str().unwrap();
    assert!(content.contains("or is gone"), "{content}");
}

/// The home is closed on a program that was shown the picture and has not
/// answered. The process that goes on takes no answer to a call it never
/// made: it is told in words what the call came to, and shown the picture in
/// that same post.
#[tokio::test]
async fn a_program_told_in_words_what_its_call_came_to_is_shown_the_picture_with_them() {
    let held = Arc::new(Mutex::new(false));
    let is_held = held.clone();
    let first = sees(&[PATH], Takes::AtOnce);
    let (home, program, _service) = thinking(move |told| match told["t"].as_str() {
        // The first process says nothing more once it is answered.
        Some("answer") => {
            *is_held.lock().unwrap() = true;
            Some(vec![json!({ "t": "accepted", "id": told["id"] })])
        }
        _ if *is_held.lock().unwrap() => None,
        _ => first(told),
    })
    .await;
    home.looks();
    testing::resident(&home.sanctum, me()).await;
    let bytes = png(1, 900);
    draws(&home, PATH, &bytes).await;
    let thread = home.say("k1", "Look").await;
    let mut carried: BoxFuture<'static, Exit> = home.carried().unwrap();
    while !*held.lock().unwrap() {
        let left =
            std::future::poll_fn(|cx| std::task::Poll::Ready(carried.as_mut().poll(cx).is_ready()));
        assert!(!left.await, "it has left already");
        tokio::time::sleep(std::time::Duration::from_micros(100)).await;
    }
    drop(carried);
    aqua::testkit::recovers(&home.aqua).await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    let posts = program.heard("post");
    assert_eq!(posts.len(), 3);
    let blocks = posts[2]["content"].as_array().unwrap();
    assert_eq!(blocks.len(), 3);
    let words = blocks[0]["text"].as_str().unwrap();
    assert!(words.contains("file-look (k0) came to:"), "{words}");
    assert!(words.contains("shown the picture itself"), "{words}");
    assert_eq!(shown(&posts[2..])[0].1, bytes);
    // The posts of before are named to the process that goes on.
    let pending = program.heard("start")[1]["pending"]
        .as_array()
        .unwrap()
        .len();
    assert_eq!(pending, 2);
}

/// A new process whose picture leaves no room for the first of two calls is told
/// what both came to, each by its own tool though the program gave both one id.
#[tokio::test]
async fn a_new_process_can_tell_two_results_of_one_id_apart_where_a_call_is_left_out() {
    let answers = Arc::new(Mutex::new(0));
    let heard = answers.clone();
    let (home, program, _service) = thinking(move |told| {
        let accepted = json!({ "t": "accepted", "id": told["id"] });
        let asks = |name: &str, arguments: Value| {
            json!({ "t": "ask", "ask": "c1", "name": name, "arguments": arguments })
        };
        let mut answers = heard.lock().unwrap();
        match (told["t"].as_str(), *answers) {
            (Some("start"), _) if !told["session"].is_null() => Some(vec![json!({ "t": "gone" })]),
            (Some("post"), 0) => Some(vec![
                accepted,
                json!({ "t": "said", "message": "m1", "text": "a".repeat(100_000) }),
                asks("note-list", json!({})),
            ]),
            (Some("answer"), 0) => {
                *answers = 1;
                Some(vec![accepted, asks("file-look", json!({ "path": PATH }))])
            }
            // The first process says nothing more once both are answered.
            (Some("answer"), _) => {
                *answers = 2;
                Some(vec![accepted])
            }
            (Some("post"), 1) => Some(vec![accepted]),
            _ => None,
        }
    })
    .await;
    home.looks();
    home.tool_says(&json!({ "notes": [] }), ScopeSet::new());
    testing::resident(&home.sanctum, me()).await;
    draws(&home, PATH, &png(1, 131_072)).await;
    let thread = home.say("k1", "Look at both").await;
    let mut carried: BoxFuture<'static, Exit> = home.carried().unwrap();
    while *answers.lock().unwrap() < 2 {
        let left =
            std::future::poll_fn(|cx| std::task::Poll::Ready(carried.as_mut().poll(cx).is_ready()));
        assert!(!left.await, "it has left already");
        tokio::time::sleep(std::time::Duration::from_micros(100)).await;
    }
    drop(carried);
    aqua::testkit::recovers(&home.aqua).await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    let posts = program.heard("post");
    let post = posts.last().unwrap();
    let texts = |of: &str| -> Vec<String> {
        let blocks = post[of].as_array().unwrap().iter();
        blocks
            .filter_map(|it| it["text"].as_str().map(str::to_owned))
            .collect()
    };
    let [left_out, came, called] = &texts("context")[..] else {
        panic!("that there was more, what the first came to, and the second call")
    };
    assert!(left_out.contains("What was said before this is left out here"));
    assert_eq!(came, "Your call note-list (c1) came to:\n{\"notes\":[]}");
    assert!(called.contains("You called file-look (c1)"), "{called}");
    let content = texts("content");
    assert!(content[0].contains("file-look (c1) came to:"));
    assert!(content[1].contains("your call c1 (file-look)"));
}
