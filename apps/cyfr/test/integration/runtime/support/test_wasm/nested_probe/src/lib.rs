// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// nested-probe: a reagent that drives `cyfr:host/invoke`, `events` and
// `clock` on command (`wit/nested-probe.wit`). `steps` runs its steps in
// order and answers each as CYFR answered it, so a test reads exactly what
// the host did; `echo` calls nothing. See ../README.md for the rebuild.

wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

use std::future::{poll_fn, Future};
use std::pin::Pin;
use std::task::Poll;

use cyfr::host::types::Error;
use cyfr::host::{clock, events, invoke};
use exports::api::{Call, Guest, Step};

type Answer = Result<Option<String>, Error>;
type Pending = Pin<Box<dyn Future<Output = Answer>>>;

/// A call a `start` began: still running, or already answered by the time
/// the step that began it returned.
enum Begun {
    Running(Pending),
    Answered(Answer),
}

struct Probe;

impl Guest for Probe {
    fn echo(input: String) -> String {
        input
    }

    async fn steps(steps: Vec<Step>) -> Vec<Answer> {
        // Indexed by the `start` step that began each call; a `wait` or a
        // `drop` takes its call out, so each is settled once.
        let mut begun: Vec<Option<Begun>> = Vec::new();
        let mut answers = Vec::with_capacity(steps.len());

        for (at, step) in steps.into_iter().enumerate() {
            begun.push(None);

            let answer = match step {
                Step::Call(call) => called(call).await,
                Step::Start(call) => {
                    begun[at] = Some(begin(called(call)).await);
                    Ok(None)
                }
                Step::Wait(index) => match taken(&mut begun, index) {
                    Begun::Running(call) => call.await,
                    Begun::Answered(answer) => answer,
                },
                Step::Drop(index) => {
                    drop(taken(&mut begun, index));
                    Ok(None)
                }
                Step::Emit(event) => events::emit(event).await.map(|()| None),
                Step::Sleep(ms) => clock::sleep(ms).await.map(|()| None),
                Step::Trap => panic!("the steps asked for a trap at step {at}"),
            };

            answers.push(answer);
        }

        // Every call still begun is dropped here, which stops it.
        drop(begun);
        answers
    }
}

export!(Probe);

/// One call through `cyfr:host/invoke`, answered as CYFR answered it.
fn called(call: Call) -> Pending {
    match call {
        Call::Run(child) => Box::pin(async move { invoke::run(child).await.map(Some) }),
        Call::Tool(tool) => Box::pin(async move {
            invoke::tool(tool.name, tool.action, tool.args).await.map(Some)
        }),
    }
}

/// Begin `call`: it is polled once, which makes the call, and kept to be
/// waited for or dropped later. A call CYFR answered at once keeps its
/// answer.
async fn begin(mut call: Pending) -> Begun {
    let answered = poll_fn(|cx| {
        Poll::Ready(match call.as_mut().poll(cx) {
            Poll::Ready(answer) => Some(answer),
            Poll::Pending => None,
        })
    })
    .await;

    match answered {
        Some(answer) => Begun::Answered(answer),
        None => Begun::Running(call),
    }
}

/// The call the `start` at `index` began, taken out to be settled; a step
/// that names none still outstanding traps.
fn taken(begun: &mut [Option<Begun>], index: u32) -> Begun {
    begun
        .get_mut(index as usize)
        .and_then(Option::take)
        .unwrap_or_else(|| panic!("step {index} began no call still outstanding"))
}
