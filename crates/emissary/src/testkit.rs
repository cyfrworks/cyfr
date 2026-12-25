// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home's operations by name, with answers a test recorded: every surface
//! is tested without the domains behind them.

use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex, PoisonError};

use prima::task::BoxFuture;
use prima::{Class, OpName, Reason, Refusal, Seq, StreamDecl, StreamName};
use sanctum::testing::Listed;
use sanctum::{Dispatch, Event, Handlers, Outcome, Source, Subscribe, Subscription};
use serde_json::Value;
use serde_json::value::{RawValue, to_raw_value};

const NOT_SCRIPTED: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_offered_here"),
    "There is no such operation here.",
);

/// Answers each operation and stream as told, and remembers what was asked.
#[derive(Default)]
pub struct ScriptedRoster {
    answers: BTreeMap<OpName, Result<Value, Refusal>>,
    streams: BTreeMap<StreamName, (&'static StreamDecl, Vec<Value>)>,
    called: Mutex<Vec<(OpName, String)>>,
}

impl ScriptedRoster {
    pub fn answers(mut self, name: &str, answer: Result<Value, Refusal>) -> Self {
        self.answers
            .insert(OpName::parse(name).expect("a catalog name"), answer);
        self
    }

    /// `items`, numbered from 1.
    pub fn streams(mut self, decl: &'static StreamDecl, items: Vec<Value>) -> Self {
        self.streams.insert(decl.name.clone(), (decl, items));
        self
    }

    /// Every call so far and its arguments as they came, in order.
    pub fn called(&self) -> Vec<(OpName, String)> {
        self.called
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }
}

fn raw(value: &Value) -> Box<RawValue> {
    to_raw_value(value).expect("a value is written")
}

impl Handlers for ScriptedRoster {
    fn call(&self, call: Dispatch) -> BoxFuture<'_, Outcome> {
        let answer = self
            .answers
            .get(&call.name)
            .cloned()
            .unwrap_or(Err(NOT_SCRIPTED));
        let asked = (call.name, call.raw.args.get().to_owned());
        self.called
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(asked);
        Box::pin(async move { answer.map(|answer| raw(&answer)) })
    }

    fn subscribe(&self, subscribe: Subscribe) -> BoxFuture<'_, Result<Subscription, Refusal>> {
        let after = subscribe.after.unwrap_or_default();
        let opened = self.streams.get(&subscribe.name).map(|(decl, items)| {
            let numbered = (1..).map(Seq).zip(items).filter(|(seq, _)| *seq > after);
            let items: VecDeque<_> = numbered
                .map(|(seq, item)| Event {
                    seq,
                    data: Arc::from(raw(item)),
                })
                .collect();
            Subscription {
                decl,
                items: Source::new(Listed(items)),
                revoked: prima::task::Token::default(),
            }
        });
        Box::pin(async { opened.ok_or(NOT_SCRIPTED) })
    }
}
