// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The rules of a turn, as rows of where it is, what happens and what it
//! comes to, and as what holds of every turn whatever happens to it.

use aqua_core::{
    Board, BrainEnd, BrainRequest, CANVAS_APPLY, CANVAS_READ, CallId, Decision, Delta, EndReason,
    Inside, MAX_MESSAGE_CHARS, Message, NewMessage, PUT_TILES, PendingCall, Phase, Picture, Place,
    Pointed, SAY_ALOUD, ScheduleNote, Settlement, StepRecord, TileEdit, TileOf, TilesSpec,
    ToolCall, ToolList, ToolOutcome, Transcript, TurnBudget, TurnEvent, TurnState, WaitFor,
    Widening, step,
};
use prima::answer::{MAX_RESULT_BYTES, TO_A_TURN};
use prima::canvas::{PartName, Pick, Pointing};
use prima::digest::Digest;
use prima::json::{self, Document, Value, object};
use prima::piece::{Piece, piece};
use prima::testkit::{read_back, stored};
use prima::{
    AthanorId, CardId, Class, MessageId, Reason, Refusal, Revision, ScopeId, ScopeSet,
    SharedThreadId, ThreadId,
};
use proptest::prelude::*;

const WHY: Refusal = Refusal::new(Class::Unavailable, Reason::new("test"), "Not now.");
const STOP: TurnEvent = TurnEvent::Stop;
const SAID: &str = r#"{"body":"Hello, all."}"#;
const PLACED: &str = r#"{"tiles":[{"tile_kind":"poll","title":"Tea?"}],"beside":true}"#;

fn person(body: &str) -> Message {
    Message::Person {
        id: MessageId::mint(1, [1; 10]),
        body: body.to_owned(),
        points: None,
        sent: None,
    }
}

fn thread() -> ThreadId {
    ThreadId::mint(1, [3; 10])
}

fn beside() -> SharedThreadId {
    SharedThreadId::mint(1, [7; 10])
}

fn id(name: &str) -> CallId {
    CallId(name.to_owned())
}

fn asks(name: &str, operation: &str, args: &str) -> ToolCall {
    ToolCall {
        id: id(name),
        operation: operation.to_owned(),
        args: args.to_owned(),
        provider: None,
    }
}

fn call(name: &str) -> ToolCall {
    let args = format!(r#"{{"entry":"r:local.{name}"}}"#);
    asks(name, "run.start", &args)
}

fn says(name: &str) -> ToolCall {
    asks(name, SAY_ALOUD, SAID)
}

fn scope(n: u8) -> ScopeSet {
    ScopeSet::from_iter([ScopeId::Athanor(AthanorId::mint(1, [n; 10]))])
}

fn came(name: &str, read: ScopeSet) -> TurnEvent {
    TurnEvent::ToolResult {
        call: id(name),
        result: ToolOutcome::of(Value::from("a page")),
        read,
    }
}

fn said(body: &str) -> TurnEvent {
    TurnEvent::BrainDone(BrainEnd::Said(body.to_owned()))
}

fn asked_all() -> TurnEvent {
    TurnEvent::BrainDone(BrainEnd::Asked)
}

fn card(n: u8) -> CardId {
    CardId::mint(1, [n; 10])
}

fn raised(name: &str, n: u8) -> TurnEvent {
    TurnEvent::CardRaised {
        call: id(name),
        card: card(n),
        read: behind(n),
    }
}

/// What the card `n` was raised from, which nothing else reads.
fn behind(n: u8) -> ScopeSet {
    scope(10 + n)
}

fn settled(name: &str, outcome: Settlement) -> TurnEvent {
    TurnEvent::CardSettled {
        call: id(name),
        outcome,
    }
}

fn widening() -> Widening {
    Widening {
        thread: beside(),
        sources: scope(1),
        audience_rev: Revision(4),
    }
}

fn held(name: &str) -> TurnEvent {
    TurnEvent::WriteHeld {
        call: id(name),
        widening: widening(),
    }
}

fn fired() -> TurnEvent {
    TurnEvent::ScheduleFired(ScheduleNote {
        body: "Water the plants.".to_owned(),
        sent: None,
    })
}

fn idle() -> TurnState {
    let offered = ["run.start", CANVAS_READ, CANVAS_APPLY, SAY_ALOUD, PUT_TILES];
    TurnState {
        phase: Phase::Idle,
        thread: thread(),
        beside: Some(beside()),
        watched: true,
        offered: ToolList(offered.map(str::to_owned).to_vec()),
        read_scopes: scope(1),
        pending: vec![],
        seconds: Vec::new(),
        held: None,
        budget: TurnBudget {
            brain_calls: 4,
            tool_calls: 4,
        },
        history: 0,
        omitted_history: false,
        transcript: Transcript::default(),
        saying: Delta::default(),
        answering: false,
    }
}

/// Where `state` is after `events`, and everything they decided.
fn after(
    mut state: TurnState,
    events: impl IntoIterator<Item = TurnEvent>,
) -> (TurnState, Vec<Decision>) {
    let mut all = Vec::new();
    for event in events {
        let (next, decided) = step(&state, event);
        state = next;
        all.extend(decided);
    }
    (state, all)
}

fn at(events: impl IntoIterator<Item = TurnEvent>) -> TurnState {
    after(idle(), events).0
}

/// At the brain, which was asked the first time.
fn asked() -> TurnState {
    at([TurnEvent::UserMessage(person("Hi"))])
}

/// At the one call `call` of an answer that is through.
fn calling(call: ToolCall) -> TurnState {
    after(asked(), [TurnEvent::BrainToolCall(call), asked_all()]).0
}

/// At a card the call of an operation waits at.
fn at_card() -> TurnState {
    after(calling(call("c1")), [raised("c1", 1)]).0
}

/// At the card of a line that was held.
fn at_held() -> TurnState {
    after(calling(says("c1")), [held("c1"), raised("c1", 1)]).0
}

/// What kind of thing was decided, for a row of the table.
#[derive(Debug, Clone, PartialEq)]
enum Did {
    CallBrain,
    CallTool,
    Post,
    Say,
    Place,
    AskScope,
    Wait,
    End(EndReason),
}

fn did(decision: &Decision) -> Did {
    match decision {
        Decision::CallBrain(_) => Did::CallBrain,
        Decision::CallTool(_) => Did::CallTool,
        Decision::PostMessage(_) => Did::Post,
        Decision::SayAloud { .. } => Did::Say,
        Decision::PutTiles(_) => Did::Place,
        Decision::RequestScopeCard(_) => Did::AskScope,
        Decision::Wait(_) => Did::Wait,
        Decision::EndTurn(why) => Did::End(why.clone()),
    }
}

fn ended(why: EndReason) -> (Phase, Vec<Did>) {
    (Phase::Ended(why.clone()), vec![Did::End(why)])
}

/// Every transition a turn makes: where it is, what happens, where it is
/// then and what it decides.
#[test]
fn a_turn_goes_from_each_place_where_the_table_says() {
    let hi = || TurnEvent::UserMessage(person("Hi"));
    type Row = (&'static str, TurnState, TurnEvent, Phase, Vec<Did>);
    let rows: Vec<Row> = vec![
        (
            "a message",
            idle(),
            hi(),
            Phase::AwaitBrain,
            vec![Did::CallBrain],
        ),
        (
            "a schedule",
            idle(),
            fired(),
            Phase::AwaitBrain,
            vec![Did::CallBrain],
        ),
        (
            "a call",
            asked(),
            TurnEvent::BrainToolCall(call("c1")),
            Phase::AwaitTool,
            vec![Did::CallTool],
        ),
        (
            "a line",
            asked(),
            TurnEvent::BrainToolCall(says("c1")),
            Phase::AwaitTool,
            vec![Did::Say],
        ),
        (
            "a tile to place",
            asked(),
            TurnEvent::BrainToolCall(asks(
                "c1",
                PUT_TILES,
                r#"{"tiles":[{"tile_kind":"poll","title":"Tea?"}]}"#,
            )),
            Phase::AwaitTool,
            vec![Did::Place],
        ),
        (
            "an answer",
            asked(),
            said("Hello."),
            Phase::Ended(EndReason::Answered),
            vec![Did::Post, Did::End(EndReason::Answered)],
        ),
        (
            "every result is in",
            calling(call("c1")),
            came("c1", scope(2)),
            Phase::AwaitBrain,
            vec![Did::CallBrain],
        ),
        (
            "a card is raised",
            calling(call("c1")),
            raised("c1", 1),
            Phase::AwaitCard,
            vec![Did::Wait],
        ),
        (
            "a write is held",
            calling(says("c1")),
            held("c1"),
            Phase::AwaitCard,
            vec![Did::AskScope],
        ),
        (
            "the card of a held write is raised",
            after(calling(says("c1")), [held("c1")]).0,
            raised("c1", 1),
            Phase::AwaitCard,
            vec![Did::Wait],
        ),
        (
            "a call is allowed",
            at_card(),
            settled("c1", Settlement::Allowed),
            Phase::AwaitTool,
            vec![Did::CallTool],
        ),
        (
            "a held write is allowed",
            at_held(),
            settled("c1", Settlement::Allowed),
            Phase::AwaitTool,
            vec![Did::Say],
        ),
        (
            "a call is denied",
            at_card(),
            settled("c1", Settlement::Denied),
            Phase::AwaitBrain,
            vec![Did::CallBrain],
        ),
        (
            "a held write is denied",
            at_held(),
            settled("c1", Settlement::Denied),
            Phase::AwaitBrain,
            vec![Did::CallBrain],
        ),
        (
            "nobody answers for a call",
            at_card(),
            settled("c1", Settlement::Unanswered),
            Phase::AwaitBrain,
            vec![Did::CallBrain],
        ),
        (
            "nobody answers for a held write",
            at_held(),
            settled("c1", Settlement::Unanswered),
            Phase::AwaitBrain,
            vec![Did::CallBrain],
        ),
    ];
    for (name, from, event, phase, decides) in rows {
        let (to, decided) = step(&from, event);
        let decided: Vec<Did> = decided.iter().map(did).collect();
        assert_eq!((to.phase, decided), (phase, decides), "{name}");
    }
    // From wherever it is and has not ended, these end it.
    let going = [asked(), calling(call("c1")), at_card(), at_held(), idle()];
    for from in going {
        for (event, why) in [
            (STOP, EndReason::Stopped),
            (TurnEvent::Timeout, EndReason::Timeout),
        ] {
            let (to, decided) = step(&from, event);
            let decided: Vec<Did> = decided.iter().map(did).collect();
            assert_eq!((to.phase.clone(), decided), ended(why), "{:?}", from.phase);
            assert_eq!((to.pending.len(), to.held), (0, None));
        }
    }
}

#[test]
fn a_message_asks_the_brain_and_its_answer_ends_the_turn() {
    let (state, decided) = step(&idle(), TurnEvent::UserMessage(person("Hi")));
    let request = BrainRequest {
        transcript: Transcript(vec![person("Hi")]),
        tools: idle().offered,
        history: 0,
    };
    assert_eq!(decided, [Decision::CallBrain(request)]);
    assert_eq!(
        (&state.phase, state.budget.brain_calls),
        (&Phase::AwaitBrain, 3)
    );
    let (state, decided) = step(&state, said("Hello."));
    let post = Decision::PostMessage(NewMessage {
        body: "Hello.".to_owned(),
    });
    assert_eq!(decided, [post, Decision::EndTurn(EndReason::Answered)]);
    assert_eq!(state.phase, Phase::Ended(EndReason::Answered));
}

#[test]
fn a_schedule_s_note_is_what_the_brain_is_asked() {
    let (state, decided) = step(&idle(), fired());
    let note = Message::Note {
        body: "Water the plants.".to_owned(),
        sent: None,
    };
    assert_eq!(state.transcript.0, [note]);
    assert!(matches!(decided[..], [Decision::CallBrain(_)]));
}

#[test]
fn a_call_is_made_and_what_it_came_to_goes_back_to_the_brain() {
    let (state, decided) = after(
        asked(),
        [
            TurnEvent::BrainDelta(Delta("I will look.".to_owned())),
            TurnEvent::BrainToolCall(call("c1")),
            asked_all(),
        ],
    );
    assert_eq!(decided, [Decision::CallTool(call("c1"))]);
    assert_eq!(state.phase, Phase::AwaitTool);

    let (state, decided) = step(&state, came("c1", scope(2)));
    let [Decision::CallBrain(request)] = &decided[..] else {
        panic!("{decided:?}")
    };
    let told = [
        person("Hi"),
        Message::Aqua {
            body: "I will look.".to_owned(),
            calls: vec![call("c1")],
        },
        Message::Tool {
            call: id("c1"),
            outcome: ToolOutcome::of(Value::from("a page")),
        },
    ];
    assert_eq!(request.transcript.0, told);
    assert_eq!((&state.phase, state.pending.len()), (&Phase::AwaitBrain, 0));
    // What it read is what it may only say to those who could.
    let mut read = scope(1);
    read.absorb(&scope(2));
    assert_eq!(state.read_scopes, read);
}

#[test]
fn the_brain_is_asked_once_every_call_of_its_answer_came_back() {
    let calls = ["c1", "c2", "c2"].map(|name| TurnEvent::BrainToolCall(call(name)));
    let (state, decided) = after(asked(), calls);
    assert_eq!(decided.len(), 2);
    // A result that comes while it still asks is kept, and the brain is not
    // asked before it is through.
    let (state, decided) = after(state, [came("c9", scope(9)), came("c2", scope(1))]);
    assert_eq!((&state.phase, decided.len()), (&Phase::AwaitTool, 0));
    assert_eq!(state.read_scopes, scope(1));
    let (state, decided) = step(&state, asked_all());
    assert_eq!((&state.phase, decided.len()), (&Phase::AwaitTool, 0));
    // Its answer is over: it asks for nothing more until it is told.
    let late = step(&state, TurnEvent::BrainToolCall(call("c3")));
    assert_eq!(late, (state.clone(), vec![]));
    let (state, decided) = step(&state, came("c1", scope(1)));
    assert_eq!(state.phase, Phase::AwaitBrain);
    assert!(matches!(decided[..], [Decision::CallBrain(_)]));
}

#[test]
fn a_brain_through_asking_after_every_result_came_is_asked_again() {
    let events = [TurnEvent::BrainToolCall(call("c1")), came("c1", scope(1))];
    let (state, decided) = after(asked(), events);
    assert_eq!((&state.phase, decided.len()), (&Phase::AwaitTool, 1));
    let (state, decided) = step(&state, asked_all());
    assert_eq!(state.phase, Phase::AwaitBrain);
    assert!(matches!(decided[..], [Decision::CallBrain(_)]));
}

/// The first of the two orders: the stop is committed first.
#[test]
fn a_stop_that_is_first_leaves_nothing_of_a_late_answer() {
    let (stopped, decided) = step(&asked(), STOP);
    assert_eq!(decided, [Decision::EndTurn(EndReason::Stopped)]);
    assert_eq!(stopped.phase, Phase::Ended(EndReason::Stopped));
    for late in [
        said("Hello."),
        TurnEvent::BrainToolCall(call("c1")),
        TurnEvent::BrainDelta(Delta("Hel".to_owned())),
        asked_all(),
        STOP,
    ] {
        // No reply, no call and nothing else: the turn is as the stop left it.
        assert_eq!(step(&stopped, late), (stopped.clone(), vec![]));
    }
}

/// The second: the answer is committed first.
#[test]
fn an_answer_that_is_first_stands_after_a_late_stop() {
    let (answered, decided) = step(&asked(), said("Hello."));
    let post = Decision::PostMessage(NewMessage {
        body: "Hello.".to_owned(),
    });
    assert_eq!(decided[0], post);
    assert_eq!(step(&answered, STOP), (answered.clone(), vec![]));
    assert_eq!(answered.phase, Phase::Ended(EndReason::Answered));
    let last = Message::Aqua {
        body: "Hello.".to_owned(),
        calls: vec![],
    };
    assert_eq!(answered.transcript.0.last(), Some(&last));
}

#[test]
fn a_stop_while_a_call_is_out_ends_the_turn_and_its_result_is_dropped() {
    let (stopped, decided) = step(&calling(call("c1")), STOP);
    assert_eq!(decided, [Decision::EndTurn(EndReason::Stopped)]);
    assert_eq!(stopped.pending, []);
    let late = step(&stopped, came("c1", scope(2)));
    assert_eq!(late, (stopped.clone(), vec![]));
}

#[test]
fn a_turn_ends_with_what_it_may_spend() {
    let poor = |brain_calls, tool_calls| TurnState {
        budget: TurnBudget {
            brain_calls,
            tool_calls,
        },
        ..idle()
    };
    let hi = || TurnEvent::UserMessage(person("Hi"));
    let calls = || TurnEvent::BrainToolCall(call("c1"));
    let cases = [
        (poor(0, 1), vec![hi()]),
        (poor(1, 0), vec![hi(), calls()]),
        (
            poor(1, 1),
            vec![hi(), calls(), asked_all(), came("c1", scope(1))],
        ),
    ];
    for (state, events) in cases {
        let (state, decided) = after(state, events);
        assert_eq!(state.phase, Phase::Ended(EndReason::Budget));
        assert_eq!(decided.last(), Some(&Decision::EndTurn(EndReason::Budget)));
    }
}

#[test]
fn a_brain_that_fails_or_is_too_slow_ends_the_turn_and_says_nothing() {
    let failed = TurnEvent::BrainDone(BrainEnd::Failed(WHY));
    for (event, why) in [
        (failed, EndReason::Failed(WHY)),
        (TurnEvent::Timeout, EndReason::Timeout),
    ] {
        let (state, decided) = step(&asked(), event);
        assert_eq!(decided, [Decision::EndTurn(why.clone())]);
        assert_eq!(state.phase, Phase::Ended(why));
    }
    // One that asked for nothing and said nothing gave no answer.
    let (state, _) = step(&asked(), asked_all());
    assert!(matches!(state.phase, Phase::Ended(EndReason::Failed(_))));
}

#[test]
fn a_call_that_does_not_read_or_was_not_offered_is_refused_and_told() {
    let bad = [
        asks("c1", "run.start", "{"),
        asks("c2", "no such tool", "{}"),
        asks("c3", "file.write", "{}"),
        asks("c4", SAY_ALOUD, r#"{"words":"x"}"#),
    ];
    let calls = bad.clone().map(TurnEvent::BrainToolCall);
    let (state, decided) = after(asked(), calls);
    // Nothing of them is done, and each is answered.
    assert_eq!((decided.len(), state.pending.len()), (0, 0));
    let (state, decided) = step(&state, asked_all());
    let [Decision::CallBrain(request)] = &decided[..] else {
        panic!("{decided:?}")
    };
    let refused = request.transcript.0.iter().filter(|message| {
        matches!(
            message,
            Message::Tool {
                outcome: ToolOutcome::Refused(_),
                ..
            }
        )
    });
    assert_eq!((refused.count(), &state.phase), (4, &Phase::AwaitBrain));
}

#[test]
fn a_turn_asked_beside_no_thread_says_nothing_aloud() {
    let alone = TurnState {
        beside: None,
        ..asked()
    };
    let place = asks(
        "c2",
        PUT_TILES,
        r#"{"tiles":[{"tile_kind":"poll","title":"Tea?"}],"beside":true}"#,
    );
    let events = [says("c1"), place].map(TurnEvent::BrainToolCall);
    let (state, decided) = after(alone.clone(), events);
    assert_eq!((decided.len(), state.pending.len()), (0, 0));
    // In its own thread it places what it likes.
    let own = asks(
        "c3",
        PUT_TILES,
        r#"{"tiles":[{"tile_kind":"poll","title":"Tea?"}]}"#,
    );
    let (_, decided) = step(&alone, TurnEvent::BrainToolCall(own));
    let [Decision::PutTiles(TilesSpec { place, .. })] = &decided[..] else {
        panic!("{decided:?}")
    };
    assert_eq!(*place, Place::Own);
}

/// A canvas's thread is the turn's to name. A brain says `beside`, or leaves
/// it out and means the turn's own, also where that was asked beside another.
#[test]
fn a_canvas_is_asked_of_the_thread_the_turn_names_and_never_of_one_a_brain_does() {
    let (own, there) = (thread().to_string(), beside().to_string());
    let alone = TurnState {
        beside: None,
        ..asked()
    };
    let drawn = |args: &str, thread: &str| {
        let filled = format!(r#"{{"thread":"{thread}",{args}}}"#);
        Ok(json::write(&json::read(filled.as_bytes()).unwrap()))
    };
    type Row = (TurnState, &'static str, Result<String, &'static str>);
    let rows: Vec<Row> = vec![
        (asked(), r#"{"base":3}"#, drawn(r#""base":3"#, &own)),
        (
            asked(),
            r#"{"base":3,"beside":false}"#,
            drawn(r#""base":3"#, &own),
        ),
        (
            asked(),
            r#"{"base":3,"beside":true}"#,
            drawn(r#""base":3"#, &there),
        ),
        (alone.clone(), r#"{"base":3}"#, drawn(r#""base":3"#, &own)),
        // One asked beside none has no thread there.
        (
            alone,
            r#"{"base":3,"beside":true}"#,
            Err("no_thread_beside"),
        ),
        // The one it is in, the one beside and any other are all its turn's
        // to name.
        (
            asked(),
            r#"{"thread":"thr_00000000-0001-7303-8303-030303030303"}"#,
            Err("arguments_malformed"),
        ),
        (
            asked(),
            r#"{"thread":null,"beside":true}"#,
            Err("arguments_malformed"),
        ),
        (asked(), r#"{"beside":"true"}"#, Err("arguments_malformed")),
        (asked(), r#"{"beside":null}"#, Err("arguments_malformed")),
    ];
    for operation in [CANVAS_READ, CANVAS_APPLY] {
        for (from, args, comes_to) in &rows {
            let wrote = asks("c1", operation, args);
            let (state, decided) = step(from, TurnEvent::BrainToolCall(wrote.clone()));
            // What was said is what the brain wrote.
            let said = state.transcript.0.iter().find_map(|message| match message {
                Message::Aqua { calls, .. } => calls.first(),
                _ => None,
            });
            assert_eq!(said, Some(&wrote), "{args}");
            match comes_to {
                Ok(filled) => {
                    let made = asks("c1", operation, filled);
                    assert_eq!(decided, [Decision::CallTool(made.clone())], "{args}");
                    assert_eq!(state.pending[0].call, wrote);
                    assert_eq!(state.decides(&id("c1")), Some(Decision::CallTool(made)));
                }
                Err(reason) => {
                    assert_eq!((decided.len(), state.pending.len()), (0, 0), "{args}");
                    let Some(Message::Tool {
                        outcome: ToolOutcome::Refused(why),
                        ..
                    }) = state.transcript.0.last()
                    else {
                        panic!("{args}")
                    };
                    assert_eq!(why.reason.as_str(), *reason, "{args}");
                }
            }
        }
    }
    // Any other operation says its thread itself.
    let named = asks("c1", "run.start", r#"{"thread":"x"}"#);
    let (_, decided) = step(&asked(), TurnEvent::BrainToolCall(named.clone()));
    assert_eq!(decided, [Decision::CallTool(named)]);
}

/// Files are offered, and taken back, in the shared thread the turn was asked
/// beside and in no other: a brain says so, and never which thread that is.
#[test]
fn files_are_offered_in_the_thread_beside_and_nowhere_else() {
    let there = beside().to_string();
    for operation in ["file.offer", "file.withdraw"] {
        let mut beside_it = asked();
        beside_it.offered.0.push(operation.to_owned());
        let alone = TurnState {
            beside: None,
            ..beside_it.clone()
        };
        let wrote = asks("c1", operation, r#"{"beside":true}"#);
        let (_, decided) = step(&beside_it, TurnEvent::BrainToolCall(wrote.clone()));
        let made = asks("c1", operation, &format!(r#"{{"thread":"{there}"}}"#));
        assert_eq!(decided, [Decision::CallTool(made)]);
        let named = asks("c1", operation, &format!(r#"{{"thread":"{there}"}}"#));
        for (from, call) in [(&alone, wrote), (&beside_it, named)] {
            let (state, decided) = step(from, TurnEvent::BrainToolCall(call));
            assert_eq!((decided.len(), state.pending.len()), (0, 0));
        }
    }
}

/// The tiles beside, and the files offered there, are listed by a brain that was
/// told no id: it says so. What names no thread goes to the owner as it is.
#[test]
fn what_is_beside_is_listed_without_its_thread_s_id() {
    let mut asked = asked();
    let lists = ["tile.list", "file.offers"];
    asked.offered.0.extend(lists.map(str::to_owned));
    let there = beside().to_string();
    let alone = TurnState {
        beside: None,
        ..asked.clone()
    };
    for list in lists {
        for (wrote, made) in [
            (
                r#"{"beside":true,"more":true}"#,
                format!(r#"{{"more":true,"thread":"{there}"}}"#),
            ),
            ("{}", "{}".to_owned()),
            (r#"{"thread":"x"}"#, r#"{"thread":"x"}"#.to_owned()),
        ] {
            let calls = asks("c1", list, wrote);
            let (_, decided) = step(&asked, TurnEvent::BrainToolCall(calls));
            assert_eq!(decided, [Decision::CallTool(asks("c1", list, &made))]);
        }
        let calls = asks("c1", list, r#"{"beside":true}"#);
        let (state, decided) = step(&alone, TurnEvent::BrainToolCall(calls));
        assert_eq!((decided.len(), state.pending.len()), (0, 0));
    }
}

/// What its person allowed is made again as it was asked for, in the same
/// thread, and is a call like the first.
#[test]
fn a_drawing_beside_is_made_again_the_same_after_a_yes() {
    let draws = asks("c1", CANVAS_APPLY, r#"{"base":3,"beside":true,"ops":[]}"#);
    let (state, first) = step(&asked(), TurnEvent::BrainToolCall(draws));
    let (state, _) = after(state, [asked_all(), raised("c1", 1)]);
    assert_eq!(state.phase, Phase::AwaitCard);
    let (_, again) = step(&state, settled("c1", Settlement::Allowed));
    assert_eq!(again, first);
    // And by a home that opens again, where nobody could say no.
    let (state, _) = after(state, [settled("c1", Settlement::Allowed)]);
    for (repeatable, repeats) in [(true, true), (false, false)] {
        let steps = vec![record(first[0].clone(), None, repeatable)];
        let (_, decided) = step(&state, TurnEvent::Recovered(steps));
        assert_eq!(decided.contains(&first[0]), repeats);
    }
}

#[test]
fn what_is_said_aloud_goes_where_the_turn_was_asked_beside_and_nowhere_else() {
    let (_, decided) = step(&asked(), TurnEvent::BrainToolCall(says("c1")));
    let line = NewMessage {
        body: "Hello, all.".to_owned(),
    };
    let aloud = Decision::SayAloud {
        call: id("c1"),
        thread: beside(),
        line,
    };
    assert_eq!(decided, [aloud]);
    let puts = asks("c2", PUT_TILES, PLACED);
    let (_, decided) = step(&asked(), TurnEvent::BrainToolCall(puts));
    let [Decision::PutTiles(spec)] = &decided[..] else {
        panic!("{decided:?}")
    };
    let place = Place::Beside(beside());
    assert_eq!((&spec.call, spec.place), (&id("c2"), place));
    assert_eq!(spec.tiles[0].title.as_deref(), Some("Tea?"));
}

/// A turn has read what a card was raised from before it waits at it, or
/// ends there: it holds that whatever its person says, and if they never do.
#[test]
fn a_turn_holds_what_a_card_was_raised_from_before_it_waits_at_it() {
    let holds = |state: &TurnState| behind(1).iter().all(|it| state.read_scopes.contains(it));
    let unwatched = TurnState {
        watched: false,
        ..calling(call("c1"))
    };
    for (from, waits) in [
        (calling(call("c1")), Decision::Wait(WaitFor::Card(card(1)))),
        (unwatched, Decision::EndTurn(EndReason::Waiting)),
        (
            after(calling(says("c1")), [held("c1")]).0,
            Decision::Wait(WaitFor::Card(card(1))),
        ),
    ] {
        assert!(!holds(&from));
        let (state, decided) = step(&from, raised("c1", 1));
        assert_eq!(decided, [waits]);
        assert!(holds(&state));
        for answer in [
            settled("c1", Settlement::Allowed),
            settled("c1", Settlement::Denied),
            STOP,
        ] {
            assert!(holds(&step(&state, answer).0));
        }
        // The card of a call that is not out is none of the turn's. It heard
        // of it all the same, and holds what that says.
        let (other, decided) = step(&from, raised("c9", 1));
        let mut hears = from;
        hears.read_scopes.absorb(&behind(1));
        assert_eq!((other, decided), (hears, vec![]));
    }
}

#[test]
fn a_held_write_asks_its_person_and_is_tried_again_only_after_their_yes() {
    let (state, decided) = step(&calling(says("c1")), held("c1"));
    assert_eq!(decided, [Decision::RequestScopeCard(widening())]);
    let kept = state.held.clone().unwrap();
    assert_eq!((kept.call, kept.widening), (id("c1"), widening()));
    let (state, decided) = step(&state, raised("c1", 1));
    assert_eq!(decided, [Decision::Wait(WaitFor::Card(card(1)))]);
    // Nothing but their yes tries it again.
    for other in [
        came("c9", scope(1)),
        raised("c1", 2),
        held("c1"),
        asked_all(),
        TurnEvent::Recovered(vec![]),
        settled("c2", Settlement::Allowed),
    ] {
        let (next, decided) = step(&state, other);
        assert!(decided.iter().all(|it| did(it) != Did::Say), "{decided:?}");
        assert!(next.held.is_some());
    }
    let (state, decided) = step(&state, settled("c1", Settlement::Allowed));
    assert_eq!(decided, [*kept.write]);
    assert_eq!((&state.phase, &state.held), (&Phase::AwaitTool, &None));
    // It is checked again where it is written, and may be held again: by
    // then somebody else may sit there.
    let (state, decided) = step(&state, held("c1"));
    assert_eq!(decided, [Decision::RequestScopeCard(widening())]);
    assert_eq!(state.phase, Phase::AwaitCard);
}

#[test]
fn a_no_to_a_card_is_told_to_the_brain_and_no_answer_is_told_as_none() {
    let said = [
        (Settlement::Denied, "denied_by_person"),
        (Settlement::Unanswered, "unanswered_by_person"),
    ];
    let cases = [at_card(), at_held()].into_iter();
    for (state, (outcome, reason)) in cases.flat_map(|state| said.map(|it| (state.clone(), it))) {
        let (state, decided) = step(&state, settled("c1", outcome));
        let [Decision::CallBrain(request)] = &decided[..] else {
            panic!("{decided:?}")
        };
        let Some(Message::Tool {
            outcome: ToolOutcome::Refused(why),
            ..
        }) = request.transcript.0.last()
        else {
            panic!("it was refused")
        };
        assert_eq!(why.reason.as_str(), reason);
        assert_eq!((state.pending.len(), state.held), (0, None));
    }
}

#[test]
fn one_write_waits_for_its_person_at_a_time() {
    let both = [says("c1"), asks("c2", SAY_ALOUD, r#"{"body":"And this."}"#)];
    let calls = both.map(TurnEvent::BrainToolCall);
    let (state, _) = after(asked(), calls.into_iter().chain([asked_all()]));
    let (state, decided) = after(state, [held("c1"), held("c2")]);
    assert_eq!(decided, [Decision::RequestScopeCard(widening())]);
    assert_eq!(state.held.as_ref().unwrap().call, id("c1"));
    assert_eq!(state.pending.len(), 1);
}

#[test]
fn what_a_brain_drew_on_to_answer_is_read_by_its_turn() {
    let (state, decided) = step(&asked(), TurnEvent::BrainDrew(scope(2)));
    assert!(decided.is_empty());
    let mut read = scope(1);
    read.absorb(&scope(2));
    assert_eq!(state.read_scopes, read);
    // A brain that is not asked answers nothing this turn reads.
    let (state, decided) = step(&idle(), TurnEvent::BrainDrew(scope(2)));
    assert!(decided.is_empty());
    assert_eq!(state.read_scopes, scope(1));
}

#[test]
fn a_turn_nobody_watches_ends_at_a_card_and_goes_on_from_it_when_it_is_settled() {
    let unwatched = TurnState {
        watched: false,
        ..asked()
    };
    let calls = [call("c1"), call("c2")].map(TurnEvent::BrainToolCall);
    let (state, _) = after(unwatched, calls.into_iter().chain([asked_all()]));
    let (ended, decided) = step(&state, raised("c1", 1));
    assert_eq!(decided, [Decision::EndTurn(EndReason::Waiting)]);
    assert_eq!(ended.phase, Phase::Ended(EndReason::Waiting));

    // What goes on is a turn of its own, from what was said.
    let again = |outcome| {
        let (kept, decided) = step(&ended, settled("c1", outcome));
        assert!(decided.is_empty() && kept.phase == ended.phase);
        step(&idle_again(kept), TurnEvent::TakenUp)
    };
    let (state, decided) = again(Settlement::Allowed);
    assert_eq!(decided, [Decision::CallTool(call("c1"))]);
    assert_eq!(state.phase, Phase::AwaitTool);
    let waited = PendingCall {
        call: call("c1"),
        card: None,
        settled: None,
    };
    assert_eq!(state.pending, [waited]);
    // The other call of that answer was not done, and the brain is told.
    let dropped = state.transcript.0.iter().filter(|message| {
        matches!(message, Message::Tool { call, outcome: ToolOutcome::Refused(_) } if *call == id("c2"))
    });
    assert_eq!(dropped.count(), 1);

    for outcome in [Settlement::Denied, Settlement::Unanswered] {
        let (state, decided) = again(outcome);
        assert!(matches!(decided[..], [Decision::CallBrain(_)]));
        assert_eq!((&state.phase, state.pending.len()), (&Phase::AwaitBrain, 0));
    }
}

/// Something else goes on in its thread while a turn waits at two cards: it
/// ends there, and goes on once one of them is settled. What waits at the
/// other waits there still: it is neither asked about again nor told as undone.
#[test]
fn a_turn_that_is_set_aside_goes_on_with_all_that_waited_for_its_person() {
    let calls = [call("c1"), call("c2"), call("c3")].map(TurnEvent::BrainToolCall);
    let (state, _) = after(asked(), calls.into_iter().chain([asked_all()]));
    // While it does anything itself there is nothing to be set aside.
    assert_eq!(step(&state, TurnEvent::SetAside), (state.clone(), vec![]));
    let (state, _) = after(state, [raised("c1", 1), raised("c2", 2)]);
    assert!(state.phase == Phase::AwaitCard && !state.only_waits());
    let (state, _) = step(&state, came("c3", scope(1)));
    assert!(state.phase == Phase::AwaitCard && state.only_waits());
    let (ended, decided) = step(&state, TurnEvent::SetAside);
    assert_eq!(decided, [Decision::EndTurn(EndReason::Waiting)]);
    assert_eq!(ended.phase, Phase::Ended(EndReason::Waiting));

    for (outcome, again) in [
        (Settlement::Allowed, &["c1"][..]),
        (Settlement::Denied, &[]),
        (Settlement::Unanswered, &[]),
    ] {
        let (kept, _) = step(&ended, settled("c1", outcome));
        let (state, decided) = step(&idle_again(kept), TurnEvent::TakenUp);
        let made: Vec<_> = again
            .iter()
            .map(|it| Decision::CallTool(call(it)))
            .collect();
        assert_eq!((decided, &state.phase), (made, &Phase::AwaitCard));
        let card = |call: &str| state.pending.iter().find(|it| it.call.id == id(call));
        assert!(card("c2").is_some_and(|it| it.card.is_some()));
        assert_eq!(state.only_waits(), again.is_empty());
    }
}

/// An answer that asks for the very same twice is one step, whatever stands for it:
/// the first is made, and the other comes to what that does.
#[test]
fn the_same_asked_twice_in_one_answer_is_one_step() {
    let worded = |id_of: &str, args: &str| ToolCall {
        id: id(id_of),
        args: args.to_owned(),
        ..call("c1")
    };
    let first = worded("c1", r#"{"a":1,"b":2}"#);
    let same = worded("c2", r#"{ "b": 2, "a": 1 }"#);
    let asks = |calls: &[&ToolCall]| {
        let calls = calls
            .iter()
            .map(|it| TurnEvent::BrainToolCall((*it).clone()));
        after(asked(), calls.chain([asked_all()]))
    };
    let (state, decided) = asks(&[&first, &same]);
    assert_eq!(decided, [Decision::CallTool(first.clone())]);
    assert_eq!(state.pending.len(), 1);
    let outcomes = |state: &TurnState| {
        let told = state.transcript.0.iter();
        let told = told.filter_map(|message| match message {
            Message::Tool { call, outcome } => Some((call.0.clone(), outcome.clone())),
            _ => None,
        });
        told.collect::<Vec<_>>()
    };
    // Done, or not known.
    for outcome in [
        ToolOutcome::of(Value::Text("so".to_owned())),
        ToolOutcome::Uncertain,
    ] {
        let came = TurnEvent::ToolResult {
            call: id("c1"),
            result: outcome.clone(),
            read: scope(1),
        };
        let (over, decided) = step(&state, came);
        assert!(matches!(decided[..], [Decision::CallBrain(_)]));
        let both = ["c1", "c2"].map(|it| (it.to_owned(), outcome.clone()));
        assert_eq!(outcomes(&over), both);
    }
    // At a card, also once the turn was set aside there.
    let (waits, _) = step(&state, raised("c1", 1));
    assert!(waits.only_waits() && refusals(&waits).is_empty());
    let (ended, _) = step(&waits, TurnEvent::SetAside);
    let (ended, _) = step(&ended, settled("c1", Settlement::Denied));
    let (denied, _) = step(&waits, settled("c1", Settlement::Denied));
    let (taken_up, _) = step(&idle_again(ended.clone()), TurnEvent::TakenUp);
    let (left, _) = step(&idle_again(ended), TurnEvent::LeftUndone);
    for state in [denied, taken_up, left] {
        let both = [("c1", "denied_by_person"), ("c2", "denied_by_person")];
        assert_eq!(refusals(&state), both);
    }
    let (_, decided) = step(&waits, settled("c1", Settlement::Allowed));
    assert_eq!(decided, [Decision::CallTool(first.clone())]);
    // What cannot be done is refused to both, and the next answer is another.
    let none = ToolCall {
        operation: "no.such".to_owned(),
        ..first.clone()
    };
    let twin = ToolCall {
        id: id("c2"),
        ..none.clone()
    };
    let (state, _) = asks(&[&none, &twin]);
    assert_eq!(refusals(&state).len(), 2);
    let (_, decided) = step(&state, TurnEvent::BrainToolCall(first.clone()));
    assert_eq!(decided, [Decision::CallTool(first.clone())]);
    // Two that ask for different things are two, and so are the same in two answers.
    let other = worded("c2", r#"{"a":1,"b":3}"#);
    assert_eq!(asks(&[&first, &other]).0.pending.len(), 2);
}

/// Two calls that are worded otherwise come to one card: that says that they are one
/// step. The second comes to what the first does, whether that waits still, is being
/// made since its person said yes, or is done.
#[test]
fn two_calls_that_come_to_one_card_are_one_step() {
    let calls = [call("c1"), call("c2")].map(TurnEvent::BrainToolCall);
    let (state, _) = after(asked(), calls.into_iter().chain([asked_all()]));
    let shared = || TurnEvent::CardShared {
        call: id("c2"),
        of: id("c1"),
        read: scope(2),
    };
    let first = || {
        [
            raised("c1", 1),
            settled("c1", Settlement::Allowed),
            came("c1", scope(1)),
        ]
    };
    for before in 1..=3 {
        let [raised, settled, came] = first();
        let mut events = vec![raised, settled, came];
        events.insert(before, shared());
        let (over, decided) = after(state.clone(), events);
        let made = decided
            .iter()
            .filter(|it| matches!(it, Decision::CallTool(_)));
        assert_eq!(made.count(), 1, "{before}");
        assert!(
            matches!(decided.last(), Some(Decision::CallBrain(_))),
            "{before}"
        );
        assert!(
            over.pending.is_empty() && over.seconds.is_empty(),
            "{before}"
        );
        let told = over
            .transcript
            .0
            .iter()
            .filter_map(|message| match message {
                Message::Tool { outcome, .. } => Some(outcome),
                _ => None,
            });
        let told: Vec<_> = told.collect();
        assert!(told.len() == 2 && told[0] == told[1], "{before}");
        assert!(
            over.read_scopes
                .contains(&scope(2).iter().next().copied().unwrap())
        );
    }
    // What is the same as the second in its words goes with it.
    let calls = [call("c1"), call("c2")];
    let third = ToolCall {
        id: id("c3"),
        ..call("c2")
    };
    let calls = calls
        .into_iter()
        .chain([third])
        .map(TurnEvent::BrainToolCall);
    let (state, _) = after(
        asked(),
        calls.chain([asked_all(), raised("c1", 1), shared()]),
    );
    assert!(state.only_waits() && state.pending.len() == 1);
    let (state, _) = step(&state, settled("c1", Settlement::Unanswered));
    let each = ["c1", "c2", "c3"].map(|it| (it, "unanswered_by_person"));
    assert_eq!(refusals(&state).len(), 3);
    assert!(each.iter().all(|it| refusals(&state).contains(it)));
}

/// Three calls of one answer are one step: the second is worded otherwise and comes to
/// the card of the first, and the third is as the second. In whatever order the brain
/// asks for them, the cards come and its person answers, it is asked what comes next
/// once, with one result for each call.
#[test]
fn each_call_has_its_one_result_in_whatever_order_its_card_comes() {
    let third = ToolCall {
        id: id("c3"),
        ..call("c2")
    };
    let shared = TurnEvent::CardShared {
        call: id("c2"),
        of: id("c1"),
        read: scope(1),
    };
    // Each with what has to be before it.
    let events = [
        (TurnEvent::BrainToolCall(call("c1")), vec![]),
        (TurnEvent::BrainToolCall(call("c2")), vec![0]),
        (TurnEvent::BrainToolCall(third), vec![1]),
        (asked_all(), vec![2]),
        (raised("c1", 1), vec![0]),
        (shared, vec![1, 4]),
        (settled("c1", Settlement::Allowed), vec![4]),
        (came("c1", scope(1)), vec![6]),
    ];
    let mut orders = vec![Vec::new()];
    for _ in &events {
        let goes_on = |order: Vec<usize>| {
            let may = |at: &usize| {
                !order.contains(at) && events[*at].1.iter().all(|it| order.contains(it))
            };
            let next: Vec<_> = (0..events.len()).filter(may).collect();
            next.into_iter().map(move |at| [&order[..], &[at]].concat())
        };
        orders = orders.into_iter().flat_map(goes_on).collect();
    }
    assert_eq!(orders.len(), 90);
    for order in orders {
        let (state, decided) = after(asked(), order.iter().map(|at| events[*at].0.clone()));
        let asks = decided
            .iter()
            .filter(|it| matches!(it, Decision::CallBrain(_)));
        assert_eq!(asks.count(), 1, "{order:?}");
        assert!(state.seconds.is_empty(), "{order:?}");
        let told = state
            .transcript
            .0
            .iter()
            .filter_map(|message| match message {
                Message::Tool { call, .. } => Some(call.clone()),
                _ => None,
            });
        let mut told: Vec<_> = told.map(|it| it.0).collect();
        told.sort();
        assert_eq!(told, ["c1", "c2", "c3"], "{order:?}");
    }
}

/// `ended`, as it is taken up again.
fn idle_again(ended: TurnState) -> TurnState {
    TurnState {
        phase: Phase::Idle,
        ..ended
    }
}

/// A turn that was set aside at a card of `c1` and at one of `c2`.
fn at_two_cards() -> TurnState {
    let calls = [call("c1"), call("c2")].map(TurnEvent::BrainToolCall);
    let (state, _) = after(asked(), calls.into_iter().chain([asked_all()]));
    let ends = [raised("c1", 1), raised("c2", 2), TurnEvent::SetAside];
    after(state, ends).0
}

/// Why each call that was refused was, by its id, in the order it is told.
fn refusals(state: &TurnState) -> Vec<(&str, &str)> {
    let told = state.transcript.0.iter();
    let refused = told.filter_map(|message| match message {
        Message::Tool {
            call,
            outcome: ToolOutcome::Refused(why),
        } => Some((call.0.as_str(), why.reason.as_str())),
        _ => None,
    });
    refused.collect()
}

/// How a card was settled is of the call that waits at it, and of no other. A
/// second word of the same card changes nothing.
#[test]
fn each_call_of_a_turn_that_ended_hears_its_own_card_alone() {
    let ended = at_two_cards();
    let (state, _) = after(
        ended,
        [
            settled("c1", Settlement::Denied),
            settled("c1", Settlement::Allowed),
        ],
    );
    let known: Vec<_> = state.settled().map(|(call, how)| (&call.id, how)).collect();
    assert_eq!(known, [(&id("c1"), Settlement::Denied)]);
    let card = |call: &str| {
        let mut waited = state.pending.iter();
        waited.find(|it| it.call.id == id(call)).unwrap().card
    };
    let (first, second) = (card("c1").unwrap(), card("c2").unwrap());
    assert!(!state.waits_at(&id("c1"), first) && state.waits_at(&id("c2"), second));
    assert!(!state.waits_at(&id("c2"), first));

    // The no is told the brain, and the yes is carried out.
    let (state, _) = step(&state, settled("c2", Settlement::Allowed));
    let (state, decided) = step(&idle_again(state), TurnEvent::TakenUp);
    assert_eq!(decided, [Decision::CallTool(call("c2"))]);
    assert_eq!(refusals(&state), [("c1", "denied_by_person")]);
}

/// Its person stopped its thread and did not say yes: a turn that ended at two
/// cards asks no brain. It is over once neither waits, each for its own reason,
/// and until then a yes to the other has it go on, which knows what became of
/// the first.
#[test]
fn what_is_left_undone_asks_no_brain_and_ends_with_the_last_card() {
    let (state, _) = step(&at_two_cards(), settled("c1", Settlement::Denied));
    let (waits, decided) = step(&idle_again(state.clone()), TurnEvent::LeftUndone);
    assert_eq!(decided, [Decision::EndTurn(EndReason::Waiting)]);
    assert_eq!(waits.pending.len(), 1);

    let (yes, _) = step(&waits, settled("c2", Settlement::Allowed));
    let (goes_on, decided) = step(&idle_again(yes), TurnEvent::TakenUp);
    assert_eq!(decided, [Decision::CallTool(call("c2"))]);
    assert_eq!(goes_on.pending.len(), 1);

    // One after the other, or both at once.
    for from in [waits, state] {
        let (late, _) = step(&from, settled("c2", Settlement::Unanswered));
        let (over, decided) = step(&idle_again(late), TurnEvent::LeftUndone);
        assert_eq!(decided, [Decision::EndTurn(EndReason::Answered)]);
        assert!(over.pending.is_empty());
        let each = [("c1", "denied_by_person"), ("c2", "unanswered_by_person")];
        assert_eq!(refusals(&over), each);
    }
}

fn record(decision: Decision, outcome: Option<ToolOutcome>, repeatable: bool) -> StepRecord {
    StepRecord {
        decision,
        outcome,
        repeatable,
    }
}

#[test]
fn a_home_that_opens_again_repeats_what_is_safe_and_says_what_is_not_known() {
    let asking = |state: &TurnState| {
        Decision::CallBrain(BrainRequest {
            transcript: state.transcript.clone(),
            tools: state.offered.clone(),
            history: state.history,
        })
    };
    // The brain was being asked: it is asked again, the same.
    let state = asked();
    let steps = vec![record(asking(&state), None, true)];
    let (next, decided) = step(&state, TurnEvent::Recovered(steps));
    assert_eq!((next, decided), (state.clone(), vec![asking(&state)]));

    // A call that is done again harmlessly is, as it was.
    let state = calling(call("c1"));
    let made = Decision::CallTool(call("c1"));
    let steps = vec![record(made.clone(), None, true)];
    let (next, decided) = step(&state, TurnEvent::Recovered(steps));
    assert_eq!((next, decided), (state.clone(), vec![made.clone()]));

    // One that may have happened is not repeated: the brain is told that
    // nobody knows.
    let steps = vec![record(made.clone(), None, false)];
    let (next, decided) = step(&state, TurnEvent::Recovered(steps));
    assert!(matches!(decided[..], [Decision::CallBrain(_)]));
    let unknown = Message::Tool {
        call: id("c1"),
        outcome: ToolOutcome::Uncertain,
    };
    assert_eq!(next.transcript.0.last(), Some(&unknown));

    // What a step came to is heard without doing it again.
    let came_to = ToolOutcome::of(Value::from("a page"));
    let steps = vec![record(made, Some(came_to.clone()), false)];
    let (next, decided) = step(&state, TurnEvent::Recovered(steps));
    assert!(matches!(decided[..], [Decision::CallBrain(_)]));
    let heard = Message::Tool {
        call: id("c1"),
        outcome: came_to,
    };
    assert_eq!(next.transcript.0.last(), Some(&heard));
}

#[test]
fn what_waits_for_its_person_is_not_repeated_by_a_home_that_opens_again() {
    for state in [
        at_card(),
        at_held(),
        at([
            TurnEvent::UserMessage(person("Hi")),
            TurnEvent::BrainToolCall(says("c1")),
            asked_all(),
            held("c1"),
        ]),
    ] {
        let steps: Vec<StepRecord> = state
            .pending
            .iter()
            .map(|it| {
                let write = state.held.as_ref().map(|held| *held.write.clone());
                let made = write.unwrap_or(Decision::CallTool(it.call.clone()));
                record(made, None, true)
            })
            .collect();
        let (next, decided) = step(&state, TurnEvent::Recovered(steps));
        assert_eq!((next, decided), (state.clone(), vec![]));
    }
}

#[test]
fn an_answer_longer_than_a_message_is_several() {
    let long = "é".repeat(MAX_MESSAGE_CHARS) + "!";
    let (_, decided) = step(&asked(), said(&long));
    let posted: Vec<_> = decided
        .iter()
        .filter_map(|decision| match decision {
            Decision::PostMessage(message) => Some(message.body.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(posted.concat(), long);
    assert_eq!(posted[1], "!");
}

#[test]
fn a_result_too_long_to_keep_is_its_beginning() {
    for long in ["é", "\"", "\u{1}"] {
        let ToolOutcome::Done(kept) = ToolOutcome::of(Value::Text(long.repeat(MAX_RESULT_BYTES)))
        else {
            panic!("it was done")
        };
        // As it is written, however much of it is escaped once more.
        let bytes = MAX_RESULT_BYTES - 16..=MAX_RESULT_BYTES;
        assert!(bytes.contains(&kept.bytes()), "{long:?} {}", kept.bytes());
        assert!(kept.value().as_text().unwrap().ends_with("too long]"));
    }
}

/// What is read a piece at a time reaches a turn whole, with the place where the
/// next piece begins.
#[test]
fn a_piece_is_kept_as_it_was_answered() {
    for whole in [
        "plain".repeat(20_000).into_bytes(),
        "\"quoted\"\n".repeat(9_000).into_bytes(),
        "說明".repeat(20_000).into_bytes(),
        vec![0xff; 90_000],
    ] {
        let (piece, next) = piece(&whole, None, TO_A_TURN).unwrap();
        let (name, text) = match piece {
            Piece::Text(text) => ("text", text.to_owned()),
            Piece::Bytes(bytes) => ("base64", prima::b64::encode(bytes)),
        };
        let said = object([(
            "piece",
            object([
                ("content", object([(name, text.as_str().into())])),
                ("next", next.unwrap().into()),
                ("revision", u64::MAX.into()),
                ("size", u64::MAX.into()),
            ]),
        )]);
        let ToolOutcome::Done(kept) = ToolOutcome::of(said.clone()) else {
            panic!("it was done")
        };
        assert!(*kept.value() == said, "{name}");
    }
}

/// A row that is longer than a turn is told of is said by what is short of it and
/// how long the rest was. Every row is there, and where the next page begins.
#[test]
fn a_row_too_long_to_tell_is_named_with_its_size_and_left_out() {
    let of = |answer: Value| {
        let ToolOutcome::Done(kept) = ToolOutcome::answered(answer) else {
            panic!("it was done")
        };
        assert!(kept.bytes() <= MAX_RESULT_BYTES, "{}", kept.bytes());
        kept.value().clone()
    };
    let read = |text: &str| json::read(text.as_bytes()).unwrap();
    let long = "\u{1f30a}".repeat(8_192);
    let note = |body: &str| {
        object([
            ("at", 1.into()),
            ("body", body.into()),
            ("note", "7".into()),
        ])
    };
    let notes = |rows: Vec<Value>| {
        object([(
            "notes",
            object([("next", "7".into()), ("notes", Value::List(rows))]),
        )])
    };
    let told =
        read(r#"{"notes":{"next":"7","notes":[{"at":1,"left_out":{"body":32770},"note":"7"}]}}"#);
    assert!(of(notes(vec![note(&long)])) == told);
    // What fits is told as it was answered.
    let short = notes(vec![note("Milk"), note(&"x".repeat(30_000))]);
    assert!(of(short.clone()) == short);
    // So is something that is described beside the rows, the longest first.
    let crew = |aqua: Value, one: Value| {
        object([(
            "crew",
            object([("aqua", aqua), ("members", Value::List(vec![one]))]),
        )])
    };
    let told = read(
        r#"{"crew":{"aqua":{"at":1,"left_out":{"body":32770},"note":"7"},
            "members":[{"at":1,"body":"Ana","note":"7"}]}}"#,
    );
    assert!(of(crew(note(&long), note("Ana"))) == told);
    // A text of its own, and a list that is no row, are told by their beginning.
    let text = object([("returned", object([("content", long.as_str().into())]))]);
    assert!(of(text).as_text().unwrap().ends_with("too long]"));
}

#[test]
fn a_transcript_is_shortened_a_question_at_a_time() {
    let answer = |body: &str| Message::Aqua {
        body: body.to_owned(),
        calls: vec![],
    };
    let whole = [
        answer("0"),
        person("a"),
        answer("1"),
        person("b"),
        answer("2"),
    ];
    assert_eq!(Transcript(whole.to_vec()).history_cut(3), Some(1));
    assert_eq!(Transcript(whole[1..].to_vec()).history_cut(2), Some(2));
    assert_eq!(Transcript(whole[3..].to_vec()).history_cut(0), None);
}

#[test]
fn shortening_keeps_the_context_and_calls_of_the_remaining_exchange() {
    let keep = [
        Message::Context {
            body: "The shared thread".to_owned(),
        },
        person("What were they discussing?"),
        Message::Aqua {
            body: String::new(),
            calls: vec![call("c1")],
        },
        Message::Tool {
            call: CallId("c1".to_owned()),
            outcome: ToolOutcome::Uncertain,
        },
    ];
    let mut whole = vec![
        Message::Note {
            body: "A webhook".to_owned(),
            sent: None,
        },
        Message::Aqua {
            body: "An earlier reply".to_owned(),
            calls: Vec::new(),
        },
    ];
    whole.extend_from_slice(&keep);
    let transcript = Transcript(whole);
    let cut = transcript.history_cut(2).unwrap();
    assert_eq!(transcript.0[cut..], keep);
    assert_eq!(Transcript(keep.to_vec()).history_cut(0), None);
}

#[test]
fn arguments_that_are_no_object_are_none() {
    for args in ["", "{", "[1]", "null"] {
        let why = asks("c1", "run.start", args).document().unwrap_err();
        assert_eq!(why.class, Class::InvalidArgument, "{args}");
    }
    assert!(call("c1").document().is_ok());
}

#[test]
fn a_turn_says_what_it_did_and_how_it_ended() {
    let events = [came("c1", scope(1)), said("Hello.")];
    let (state, _) = after(calling(call("c1")), events);
    assert_eq!(state.summary(), "Called run.start. Answered.");
    let (stopped, _) = after(calling(call("c1")), [STOP]);
    assert_eq!(stopped.summary(), "Called run.start. Stopped.");
    let (late, _) = after(calling(call("c1")), [TurnEvent::Timeout]);
    assert_eq!(late.summary(), "Called run.start. Ran out of time.");
}

/// Of a turn that called nothing there is no more to say than what was said in
/// it, however it ended.
#[test]
fn a_turn_that_called_nothing_says_nothing_of_itself() {
    let ends = |event| step(&asked(), event).0;
    let answered = after(asked(), [said("Hello.")]).0;
    assert_eq!(answered.phase, Phase::Ended(EndReason::Answered));
    let failed = TurnEvent::BrainDone(BrainEnd::Failed(Refusal::new(
        Class::Unavailable,
        Reason::new("provider_away"),
        "The service your Aqua thinks with does not answer.",
    )));
    let late = TurnEvent::Timeout;
    for silent in [answered, asked(), ends(STOP), ends(failed), ends(late)] {
        assert_eq!(silent.summary(), "", "{:?}", silent.phase);
    }
}

/// What a person points at who picked the part `name` of a model.
fn points(name: &str) -> Pointed {
    let pick = Pick {
        part_name: Some(PartName::parse(name).unwrap()),
        ..Pick::default()
    };
    let at = Pointing {
        revision: Revision(57),
        nodes: Vec::new(),
        spot: None,
        row: None,
        pick: Some(Box::new(pick)),
    };
    Pointed { at, on: Board::Own }
}

/// What a call came to that looked at the picture at `path`.
fn looked(path: &str, revision: u64) -> ToolOutcome {
    ToolOutcome::Looked {
        answer: Document::parse(r#"{"picture":{}}"#).unwrap(),
        picture: Picture {
            path: path.to_owned(),
            revision: Revision(revision),
            hash: Digest::of(path.as_bytes()),
            media_type: "image/png".to_owned(),
        },
    }
}

#[test]
fn the_newest_picture_is_the_one_that_was_looked_at_last() {
    let result = |name: &str, outcome| Message::Tool {
        call: id(name),
        outcome,
    };
    let said = Transcript(vec![
        person("Hi"),
        result("c1", looked("data/a.png", 1)),
        result("c2", looked("data/b.png", 2)),
        result("c3", ToolOutcome::of(Value::from("a page"))),
    ]);
    let (at, call, picture) = said.newest_picture().unwrap();
    assert_eq!((at, call), (2, &id("c2")));
    assert_eq!(picture.path, "data/b.png");
    assert_eq!(Transcript(vec![person("Hi")]).newest_picture(), None);
}

#[test]
fn a_state_is_stored_and_read_back() {
    let at_picture = TurnEvent::ToolResult {
        call: id("c1"),
        result: looked("data/a.png", 1),
        read: scope(2),
    };
    let pointing = Message::Person {
        id: MessageId::mint(1, [1; 10]),
        body: "This one".to_owned(),
        points: Some(points("plate")),
        sent: None,
    };
    for state in [
        idle(),
        asked(),
        calling(call("c1")),
        at_card(),
        at_held(),
        after(calling(call("c1")), [at_picture]).0,
        at([TurnEvent::UserMessage(pointing)]),
    ] {
        let text = stored(&state);
        assert_eq!(read_back::<TurnState>(&text), state);
    }
    let (ended, _) = step(&asked(), STOP);
    let text = stored(&ended);
    assert!(text.contains(r#""phase":{"ended":"stopped"}"#), "{text}");
}

#[test]
fn nothing_a_brain_wrote_is_printed() {
    const WRITTEN: &str = "hunter2";
    let text = || WRITTEN.to_owned();
    let named = || CallId(text());
    let call = ToolCall {
        id: named(),
        operation: text(),
        args: text(),
        provider: Some(text()),
    };
    let answer = Document::parse(r#"{"hunter2":"hunter2"}"#).unwrap();
    let state = TurnState {
        saying: Delta(text()),
        pending: vec![PendingCall {
            call: call.clone(),
            card: None,
            settled: None,
        }],
        transcript: Transcript(vec![
            Message::Note {
                body: text(),
                sent: None,
            },
            Message::Person {
                id: MessageId::mint(1, [1; 10]),
                body: text(),
                points: Some(points(WRITTEN)),
                sent: None,
            },
            Message::Tool {
                call: named(),
                outcome: looked(WRITTEN, 1),
            },
            Message::Aqua {
                body: text(),
                calls: vec![call.clone()],
            },
            Message::Tool {
                call: named(),
                outcome: ToolOutcome::Done(answer.clone()),
            },
        ]),
        ..idle()
    };
    let events = [
        TurnEvent::BrainDelta(Delta(text())),
        TurnEvent::BrainToolCall(call.clone()),
        TurnEvent::BrainDone(BrainEnd::Said(text())),
        TurnEvent::ToolResult {
            call: named(),
            result: ToolOutcome::Done(answer.clone()),
            read: scope(1),
        },
        TurnEvent::ToolResult {
            call: named(),
            result: looked(WRITTEN, 1),
            read: scope(1),
        },
        settled(WRITTEN, Settlement::Allowed),
        TurnEvent::ScheduleFired(ScheduleNote {
            body: text(),
            sent: None,
        }),
    ];
    let decisions = [
        Decision::CallTool(call),
        Decision::CallBrain(BrainRequest {
            transcript: state.transcript.clone(),
            tools: idle().offered,
            history: state.history,
        }),
        Decision::PostMessage(NewMessage { body: text() }),
        Decision::SayAloud {
            call: named(),
            thread: beside(),
            line: NewMessage { body: text() },
        },
        Decision::PutTiles(TilesSpec {
            call: named(),
            place: Place::Own,
            tiles: vec![TileEdit {
                of: TileOf::New { name: Some(text()) },
                kind: Some(text()),
                title: Some(text()),
                text: Some(text()),
                mark: None,
                asks: None,
                choices: Some(vec![text()]),
                inside: Inside::Keep,
                after: None,
                params: Some(answer),
            }],
        }),
    ];
    for printed in [
        format!("{state:?}{state:#?}"),
        format!("{:?}", state.transcript),
        format!("{events:?}{events:#?}"),
        format!("{decisions:?}{decisions:#?}"),
    ] {
        // Nor is it here, when it is.
        assert!(!printed.contains(WRITTEN));
    }
}

/// Anything that can happen to a turn, of a few calls by name: what fits
/// where the turn is, and what does not.
fn any_event() -> impl Strategy<Value = TurnEvent> {
    let name = prop_oneof![Just("c1"), Just("c2"), Just("c3")];
    let asked = (
        name.clone(),
        prop_oneof![
            Just(("run.start", "{}")),
            Just(("run.start", "{")),
            Just(("file.write", "{}")),
            Just(("nothing", "{}")),
            Just((SAY_ALOUD, SAID)),
            Just((SAY_ALOUD, "{}")),
            Just((PUT_TILES, PLACED)),
            Just((
                PUT_TILES,
                r#"{"tiles":[{"tile_kind":"poll","title":"Tea?"}]}"#
            )),
            Just((CANVAS_READ, "{}")),
            Just((CANVAS_APPLY, r#"{"base":0,"beside":true}"#)),
            Just((CANVAS_APPLY, r#"{"base":0,"thread":"x"}"#)),
        ],
    )
        .prop_map(|(name, (operation, args))| {
            TurnEvent::BrainToolCall(asks(name, operation, args))
        });
    let outcome = prop_oneof![
        Just(Settlement::Allowed),
        Just(Settlement::Denied),
        Just(Settlement::Unanswered),
    ];
    let step_of = (name.clone(), any::<bool>(), any::<bool>(), any::<bool>()).prop_map(
        |(name, aloud, came, repeatable)| {
            let made = if aloud {
                Decision::SayAloud {
                    call: id(name),
                    thread: beside(),
                    line: NewMessage {
                        body: "Hello, all.".to_owned(),
                    },
                }
            } else {
                Decision::CallTool(call(name))
            };
            let outcome = came.then(|| ToolOutcome::of(Value::from("a page")));
            record(made, outcome, repeatable)
        },
    );
    // Calls, their cards and what becomes of those come most often: a turn
    // gets to few places without them.
    let calls = prop_oneof![
        3 => asked,
        1 => Just(asked_all()),
        3 => (name.clone(), 1..3u8).prop_map(|(name, n)| raised(name, n)),
        1 => (name.clone(), outcome).prop_map(|(name, outcome)| settled(name, outcome)),
        1 => (name.clone(), 1..4u8).prop_map(|(name, read)| came(name, scope(read))),
        1 => name.prop_map(held),
    ];
    let others = prop_oneof![
        Just(TurnEvent::UserMessage(person("Hi"))),
        Just(fired()),
        Just(TurnEvent::BrainDelta(Delta("Hel".to_owned()))),
        (1..4u8).prop_map(|read| TurnEvent::BrainDrew(scope(read))),
        proptest::collection::vec(step_of, 0..3).prop_map(TurnEvent::Recovered),
    ];
    let ends = prop_oneof![
        Just(said("Hello.")),
        Just(TurnEvent::BrainDone(BrainEnd::Failed(WHY))),
        Just(STOP),
        Just(TurnEvent::SetAside),
        Just(TurnEvent::TakenUp),
        Just(TurnEvent::LeftUndone),
        Just(TurnEvent::Timeout),
    ];
    prop_oneof![20 => calls, 10 => others, 1 => ends]
}

/// What happens to a turn. Most begin with a question.
fn any_events() -> impl Strategy<Value = Vec<TurnEvent>> {
    let events = proptest::collection::vec(any_event(), 0..40);
    (0..4u8, events).prop_map(|(asked, mut events)| {
        if asked > 0 {
            events.insert(0, TurnEvent::UserMessage(person("Hi")));
        }
        events
    })
}

fn any_beginning() -> impl Strategy<Value = TurnState> {
    (any::<bool>(), any::<bool>(), 0..6u32, 0..6u32).prop_map(
        |(is_beside, watched, brain_calls, tool_calls)| TurnState {
            beside: is_beside.then(beside),
            watched,
            budget: TurnBudget {
                brain_calls,
                tool_calls,
            },
            ..idle()
        },
    )
}

/// The thread `decision` asks a canvas of.
fn of_a_canvas(decision: &Decision) -> Option<String> {
    let Decision::CallTool(call) = decision else {
        return None;
    };
    if ![CANVAS_READ, CANVAS_APPLY].contains(&call.operation.as_str()) {
        return None;
    }
    let args = call.document().unwrap();
    Some(args.value().get("thread")?.as_text()?.to_owned())
}

/// Whether `decision` writes where others read for the call `call`.
fn is_write_of(decision: &Decision, call: &CallId) -> bool {
    let aloud = matches!(did(decision), Did::Say | Did::Place);
    aloud && decision.call() == Some(call)
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 256, failure_persistence: None, ..ProptestConfig::default() })]

    /// Whatever happens to a turn, in whatever order: it decides something
    /// and does not fail, its end is its end but for what its cards came to
    /// since, what it drew on is never less, it holds what a card was raised from before it waits there, and
    /// a held write is tried again by its person's yes alone.
    #[test]
    fn every_turn_keeps_its_rules(
        begins in any_beginning(),
        events in any_events(),
    ) {
        let mut state = begins;
        for event in events {
            let (next, decided) = step(&state, event.clone());
            // The same from the same, always.
            prop_assert_eq!(&step(&state, event.clone()), &(next.clone(), decided.clone()));
            if let Phase::Ended(_) = state.phase {
                // It keeps how each card it ended at was settled, once.
                let mut heard = state.clone();
                for (was, is) in heard.pending.iter_mut().zip(&next.pending) {
                    was.settled = was.settled.or(is.settled);
                }
                prop_assert_eq!((&next, decided.len()), (&heard, 0));
            } else {
                prop_assert!(next.settled().next().is_none());
            }
            prop_assert!(state.read_scopes.iter().all(|it| next.read_scopes.contains(it)));
            if let Some(held) = &state.held {
                let allowed = matches!(
                    &event,
                    TurnEvent::CardSettled { call, outcome: Settlement::Allowed } if *call == held.call
                );
                let again = decided.iter().any(|it| is_write_of(it, &held.call));
                prop_assert!(allowed || !again, "a held write was tried again by {event:?}");
            }
            // No turn hears of a card before it holds what that was raised
            // from, whether or not it waits there.
            let has_ended = matches!(state.phase, Phase::Ended(_));
            if let TurnEvent::CardRaised { read, .. } = &event && !has_ended {
                prop_assert!(read.iter().all(|it| next.read_scopes.contains(it)));
            }
            // It asks a canvas of its own thread, or of the one beside.
            for made in decided.iter().filter_map(of_a_canvas) {
                let there = next.beside.map(|it| it.to_string());
                prop_assert!(made == thread().to_string() || Some(made) == there);
            }
            // Where it is fits what it has out.
            let at_card = next.held.is_some() || next.pending.iter().any(|it| it.card.is_some());
            match &next.phase {
                Phase::Idle | Phase::AwaitBrain => {
                    prop_assert!(next.pending.is_empty() && next.held.is_none());
                }
                Phase::AwaitTool => prop_assert!(!at_card),
                Phase::AwaitCard => prop_assert!(at_card),
                Phase::Ended(why) => {
                    // What waits at a card outlasts a turn that ends there.
                    let waits = *why == EndReason::Waiting;
                    let mut left = next.pending.iter();
                    prop_assert!(left.all(|it| waits && it.card.is_some()) && next.held.is_none());
                    let ends = decided.iter().filter(|it| matches!(it, Decision::EndTurn(_)));
                    let first = !matches!(state.phase, Phase::Ended(_));
                    prop_assert_eq!(ends.count(), usize::from(first));
                    if first {
                        prop_assert_eq!(decided.last(), Some(&Decision::EndTurn(why.clone())));
                    }
                }
            }
            // No budget is ever spent past what there was.
            prop_assert!(next.budget.brain_calls <= state.budget.brain_calls);
            prop_assert!(next.budget.tool_calls <= state.budget.tool_calls);
            state = next;
        }
    }
}
