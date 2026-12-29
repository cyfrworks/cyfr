// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The wire a home's witness speaks, held to the vector both ends read, and
//! what a home makes of one that does not answer as it is to.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use prima::digest::{decode_hex, encode_hex};
use prima::testkit::{cases, integer, own_vectors, text};
use serde_json::Value as Json;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::UnixListener;
use tokio::task::JoinHandle;

use super::*;

fn mark(of: &Json) -> Option<Mark> {
    of.is_object().then(|| Mark {
        generation: Generation::new(integer(&of["generation"])).unwrap(),
        authority_rev: integer(&of["authority_rev"]),
    })
}

fn home() -> HomeId {
    HomeId::parse("abcdefghijklmnop").unwrap()
}

fn asks_of(ask: &Json) -> Asks {
    match text(&ask["op"]) {
        "read" => Asks::Read,
        "report" => Asks::Report(mark(ask).unwrap()),
        other => panic!("{other}"),
    }
}

/// What a witness is asked, as strictly as one is to read it.
fn asked(said: &[u8]) -> Option<(HomeId, Asks)> {
    let Ok(Value::Object(mut said)) = json::read(said) else {
        return None;
    };
    let mut word = |name| said.remove(name);
    let (version, home, op) = (word("v")?, word("home")?, word("op")?);
    let home = HomeId::parse(home.as_text()?).ok()?;
    let asks = match op.as_text()? {
        "read" => Asks::Read,
        "report" => Asks::Report(Mark {
            generation: Generation::new(word("generation")?.as_integer()?)?,
            authority_rev: word("authority_rev")?.as_integer()?,
        }),
        _ => return None,
    };
    (version.as_text() == Some(VERSION) && said.is_empty()).then_some((home, asks))
}

fn unframed(bytes: &str) -> Vec<u8> {
    let length = decode_hex::<4>(&bytes[..8]).unwrap();
    let text: Vec<u8> = (8..bytes.len())
        .step_by(2)
        .map(|at| u8::from_str_radix(&bytes[at..at + 2], 16).unwrap())
        .collect();
    assert_eq!(u32::from_be_bytes(length) as usize, text.len());
    text
}

fn is_of(answer: Option<Answer>) -> Option<(&'static str, Option<Mark>)> {
    Some(match answer? {
        Answer::Kept(mark) => ("kept", Some(mark)),
        Answer::Nothing => ("nothing", None),
        Answer::Refused => ("refused", None),
        Answer::Unknown => ("unknown", None),
    })
}

#[test]
fn a_question_and_an_answer_are_as_the_vector_has_them() {
    let vectors = own_vectors("witness_wire");
    assert!(!text(vectors.section("comment")).is_empty());
    assert_eq!(text(vectors.section("version")), VERSION);
    let bounds = vectors.section("bounds");
    assert_eq!(integer(&bounds["text_bytes"]), MAX_BYTES as u64);
    let within = u64::try_from(ANSWERS_WITHIN.as_millis()).unwrap();
    assert_eq!(integer(&bounds["within_ms"]), within);
    for case in vectors.cases("asks") {
        let (why, bytes) = (text(&case["why"]), text(&case["bytes"]));
        let asks = asks_of(&case["ask"]);
        assert_eq!(encode_hex(&asks.written(home()).unwrap()), bytes, "{why}");
        assert_eq!(asked(&unframed(bytes)), Some((home(), asks)), "{why}");
    }
    for case in vectors.cases("asks_refused") {
        let said = text(&case["text"]);
        assert_eq!(asked(said.as_bytes()), None, "{}: {said}", case["why"]);
    }
    for case in vectors.cases("answers") {
        let (why, answer) = (text(&case["why"]), &case["answer"]);
        let read = Answer::read(&unframed(text(&case["bytes"])));
        let of = is_of(read).unwrap();
        let kept = (of.0 == "kept").then(|| mark(answer).unwrap());
        assert_eq!(of, (text(&answer["is"]), kept), "{why}");
    }
    for case in vectors.cases("answers_refused") {
        let said = text(&case["text"]);
        assert_eq!(
            Answer::read(said.as_bytes()),
            None,
            "{}: {said}",
            case["why"]
        );
    }
    for case in vectors.cases("keeps") {
        let [kept, told, then] = ["kept", "told", "then"].map(|name| mark(&case[name]));
        let told = told.unwrap();
        let is = kept.map_or(told, |kept| kept.furthest(told));
        assert_eq!(Some(is), then, "{}", case["why"]);
    }
}

/// A socket of a test's own that answers each connection with what the test
/// says, and counts them.
struct Scripted {
    at: PathBuf,
    asked: Arc<AtomicUsize>,
    answers: JoinHandle<()>,
}

impl Drop for Scripted {
    fn drop(&mut self) {
        self.answers.abort();
        let _ = std::fs::remove_file(&self.at);
    }
}

fn place() -> PathBuf {
    static MADE: AtomicUsize = AtomicUsize::new(0);
    let nth = MADE.fetch_add(1, Ordering::Relaxed);
    let name = format!("cyfrd-witness-{}-{nth}", std::process::id());
    std::env::temp_dir().join(name)
}

/// `says` is the bytes of the answer to the question of that number. None
/// answers nothing, and keeps whoever asked waiting.
fn scripted(says: impl Fn(usize) -> Option<Vec<u8>> + Send + 'static) -> Scripted {
    let (at, asked) = (place(), Arc::<AtomicUsize>::default());
    let listener = UnixListener::bind(&at).unwrap();
    let counts = asked.clone();
    #[expect(
        clippy::disallowed_methods,
        reason = "a test starts work of its own, under no home's scope"
    )]
    let answers = tokio::spawn(async move {
        let mut kept = Vec::new();
        while let Ok((mut stream, _)) = listener.accept().await {
            let length = stream.read_u32().await.unwrap();
            let mut said = vec![0; length as usize];
            stream.read_exact(&mut said).await.unwrap();
            assert!(super::tests::asked(&said).is_some());
            match says(counts.fetch_add(1, Ordering::SeqCst)) {
                Some(bytes) => drop(stream.write_all(&bytes).await),
                None => kept.push(stream),
            }
        }
    });
    Scripted { at, asked, answers }
}

fn host(at: &Path) -> Keeper {
    Keeper::new(home(), Some(at), Path::new("/nowhere/teller.sock"))
}

fn kept(mark: Mark) -> Vec<u8> {
    let (generation, reduced) = (mark.generation.get(), mark.authority_rev);
    let said = format!(
        r#"{{"v":"{VERSION}","is":"kept","generation":{generation},"authority_rev":{reduced}}}"#
    );
    framed(said.as_bytes())
}

/// What `answered` of the vector says is what the home makes of each answer.
#[tokio::test]
async fn an_answer_that_says_less_than_was_told_acknowledges_nothing() {
    let vectors = own_vectors("witness_wire");
    for case in cases(vectors.section("answered")) {
        let why = text(&case["why"]);
        let has = mark(&case["kept"]);
        let says = has.map_or_else(
            || framed(format!(r#"{{"v":"{VERSION}","is":"nothing"}}"#).as_bytes()),
            kept,
        );
        let witness = scripted(move |_| Some(says.clone()));
        let keeper = host(&witness.at);
        let takes = case["takes"] == true;
        if text(&case["op"]) == "read" {
            assert_eq!(keeper.has().await, Ok(has), "{why}");
            assert!(takes);
            // What it is read to have is not yet what it was told.
            assert_eq!(keeper.kept(), None, "{why}");
            continue;
        }
        let told = keeper.keeps(mark(&case["told"]).unwrap()).await;
        let expected = has.filter(|_| takes).ok_or(UNREACHED);
        assert_eq!(told, expected, "{why}");
        assert_eq!(keeper.kept(), has.filter(|_| takes), "{why}");
    }
}

/// Whatever is no answer is as if there were none, and what is another home's
/// is not asked again. A witness that is not there, and is there later, is
/// found by the next question.
#[tokio::test]
async fn a_witness_that_does_not_answer_as_one_is_silent() {
    let mark = Mark::of(Generation::FIRST);
    let absent = place();
    let keeper = host(&absent);
    assert_eq!(keeper.has().await, Err(UNREACHED));
    assert_eq!(keeper.keeps(mark).await, Err(UNREACHED));
    let long = framed(&vec![b' '; MAX_BYTES + 1]);
    let word = |is: &str| framed(format!(r#"{{"v":"{VERSION}","is":"{is}"}}"#).as_bytes());
    let answers = [
        (Vec::new(), UNREACHED),
        (kept(mark)[..20].to_vec(), UNREACHED),
        (framed(b"kept"), UNREACHED),
        (long, UNREACHED),
        (word("unknown"), UNREACHED),
        (word("refused"), REFUSED),
        (kept(mark), UNREACHED),
    ];
    let [says, comes] = [
        answers.clone().map(|it| it.0),
        answers.clone().map(|it| it.0),
    ];
    let last = answers.len() - 1;
    drop(comes);
    let witness = scripted(move |nth| Some(says[nth.min(last)].clone()));
    let keeper = host(&witness.at);
    for (nth, (_, why)) in answers.into_iter().enumerate().take(last) {
        assert_eq!(keeper.keeps(mark).await, Err(why), "{nth}");
        assert_eq!(keeper.kept(), None);
    }
    assert_eq!(keeper.keeps(mark).await, Ok(mark));
    // What it has, it is not told again.
    assert_eq!(keeper.keeps(mark).await, Ok(mark));
    assert_eq!(witness.asked.load(Ordering::SeqCst), last + 1);
}

/// What cannot be written as it is is told to nobody: nobody is connected to.
#[tokio::test]
async fn a_number_that_json_does_not_spell_is_told_to_nobody() {
    let witness = scripted(|_| None);
    let keeper = host(&witness.at);
    let most = prima::json::MAX_SAFE_INTEGER;
    let told = |authority_rev| Mark {
        authority_rev,
        ..Mark::of(Generation::FIRST)
    };
    assert_eq!(keeper.keeps(told(most + 1)).await, Err(UNWRITABLE));
    assert_eq!(witness.asked.load(Ordering::SeqCst), 0);
    assert!(Asks::Report(told(most)).written(home()).is_ok());
}

/// One that takes a question and says nothing is waited for so long and no
/// longer.
#[tokio::test(start_paused = true)]
async fn a_witness_that_says_nothing_is_waited_for_a_while() {
    let witness = scripted(|_| None);
    let keeper = host(&witness.at);
    let began = tokio::time::Instant::now();
    assert_eq!(keeper.has().await, Err(UNREACHED));
    assert_eq!(began.elapsed(), ANSWERS_WITHIN + WAITS_MORE);
}
