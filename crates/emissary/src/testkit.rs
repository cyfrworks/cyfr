// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home's operations by name, with answers a test recorded: every surface
//! is tested without the domains behind them. And a build of Prism's, for a
//! test that has none.

use std::collections::{BTreeMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use prima::op::{CallerClass, Door, Effect, Reduces, Replay, ScopeClass, TurnCard};
use prima::task::BoxFuture;
use prima::{
    Catalog, Class, GateRejection, OpDecl, OpName, Plane, Reason, Refusal, Seq, StreamDecl,
    StreamName,
};
use sanctum::testing::Listed;
use sanctum::{Dispatch, Ends, Event, Handlers, Outcome, Source, Subscribe, Subscription};
use serde_json::Value;
use serde_json::value::{RawValue, to_raw_value};

const NOT_SCRIPTED: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_offered_here"),
    "This CYFR can't do that.",
);

/// Answers each operation and stream as told, and remembers what was asked.
#[derive(Default)]
pub struct ScriptedRoster {
    answers: BTreeMap<OpName, Result<Value, GateRejection>>,
    streams: BTreeMap<StreamName, (&'static StreamDecl, Vec<Value>)>,
    called: Mutex<Vec<(OpName, String)>>,
}

impl ScriptedRoster {
    pub fn answers(mut self, name: &str, answer: Result<Value, GateRejection>) -> Self {
        self.answers
            .insert(OpName::parse(name).expect("a catalog name"), answer);
        self
    }

    /// Every name it answers, for the Gate in front of it. What answers them
    /// is in no crate a surface may name, so none has a type.
    pub fn catalog(&self) -> Catalog {
        let decl = |name: &OpName| OpDecl {
            name: name.clone(),
            owner: "scripted",
            effect: Effect::Write,
            planes: &[Plane::External, Plane::Run, Plane::Turn],
            turn_card: Some(TurnCard::None),
            caller: CallerClass::Any,
            scope: ScopeClass::Athanor,
            kernel_only: false,
            door: Door::Sync,
            fresh: None,
            replay: Replay::Keyed,
            reduces_authority: Reduces::No,
            gives_room: false,
            recorded: true,
            resource: None,
            labels: &[],
            worded: &[],
            as_written: &[],
            whether: &[],
            summary: "",
            args_schema: None,
            title: "Act",
            sentence: None,
        };
        let named = self.answers.keys().fold(Catalog::default(), |all, name| {
            all.listing(Box::leak(Box::new(decl(name))))
        });
        let streams = self.streams.values();
        streams.fold(named, |all, (decl, _)| all.listing_stream(decl))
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
            .unwrap_or_else(|| Err(NOT_SCRIPTED.into()));
        let asked = (call.name, call.raw.args.get().to_owned());
        self.called
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(asked);
        Box::pin(async move { answer.map(|answer| raw(&answer).into()) })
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
            Subscription::new(decl, Source::new(Listed(items)), Ends::default())
        });
        Box::pin(async { opened.ok_or(NOT_SCRIPTED) })
    }
}

/// A folder of a test's own, gone when this is.
pub struct Folder(PathBuf);

impl Folder {
    pub fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        // A test that failed is already on its way out.
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A build of Prism's as `web/prism/build.mjs` leaves one, with a word or two
/// where each file's own would be. One of them, `stage.js`, is longer than
/// what a connection holds of an answer that nobody reads.
pub fn prism() -> Folder {
    static MADE: AtomicUsize = AtomicUsize::new(0);
    let nth = MADE.fetch_add(1, Ordering::Relaxed);
    let name = format!("cyfr-prism-{}-{nth}", std::process::id());
    let folder = Folder(std::env::temp_dir().join(name));
    let app = "_app/d5f8d387d67793f9";
    let stage = "0;".repeat(512 * 1024);
    let files = [
        (
            "manifest.json".to_owned(),
            r#"{
              "kernel": {
                "document": "index.html", "account_directory": "{{account_directory}}",
                "script": "_k/404fabe7b6d099cf.js", "gzip_bytes": 1
              },
              "app": {
                "hash": "d5f8d387d67793f9", "root": "_app/d5f8d387d67793f9/",
                "files": ["app.css", "app.js", "index.html", "inventory.json", "nunito.woff2", "stage.js"]
              }
            }"#,
        ),
        (
            "index.html".to_owned(),
            r#"<!doctype html>
<html lang="en" data-account-directory="{{account_directory}}"><head></head><body></body></html>
"#,
        ),
        ("_k/404fabe7b6d099cf.js".to_owned(), "\"the kernel\";"),
        (format!("{app}/app.css"), "p{}"),
        (format!("{app}/app.js"), "\"the application\";"),
        (format!("{app}/index.html"), "<!doctype html><p>"),
        (format!("{app}/inventory.json"), "{}"),
        (format!("{app}/nunito.woff2"), "wOF2 fixture"),
        (format!("{app}/stage.js"), &stage),
    ];
    for (name, text) in files {
        let path = folder.0.join(name);
        let within = path.parent().expect("it is below the folder");
        std::fs::create_dir_all(within).expect("a test's folder is made");
        std::fs::write(path, text).expect("a test's file is written");
    }
    folder
}
