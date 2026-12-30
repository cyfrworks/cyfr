// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whose a home is that is kept in object storage: one record there, at which
//! every node that would open it looks. Each change of it is one conditional
//! write in the place of the version its writer read, so of two nodes one has
//! the home and the other is told so. It is the one fence there is: a segment
//! or a copy is of the home once this record says so, whoever wrote it.

use prima::digest::{Digest, encode_hex};
use prima::json::{self, Members, Value, object};
use prima::{Generation, HomeId, jcs};

use crate::replica::Replica;
use crate::replica::bucket::{Bucket, CLAIM, Got, If, Put};

/// The most bytes a record has.
const MAX_RECORD: usize = 64 * 1024;
/// A claim larger than this needs a fresh copy before the home serves.
pub(crate) const SERVING_BYTES: usize = MAX_RECORD / 2;

/// A place in the home's log. All that was committed up to there is in the
/// storage once the record has it as `at`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Place {
    /// The segment, counted from the home's first.
    pub(crate) seq: u64,
    /// Each segment and all before it, by what they hash to.
    pub(crate) chain: Digest,
    /// How many bytes of log there were by then.
    pub(crate) bytes: u64,
    /// What the lease of the home's file said there, by which a file that is
    /// older is told from one that is newer.
    pub(crate) generation: Generation,
    pub(crate) fence: u64,
}

/// A whole copy of the home's file, on which the log after `seq` goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Base {
    pub(crate) seq: u64,
    pub(crate) chain: Digest,
    pub(crate) bytes: u64,
    /// What the list of its pieces hashes to.
    pub(crate) pieces: Digest,
    /// Unix milliseconds.
    pub(crate) made_at: u64,
}

/// Segments that one opening wrote, one after another.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Run {
    pub(crate) generation: Generation,
    pub(crate) from: u64,
    pub(crate) to: u64,
}

/// The record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Record {
    pub(crate) home: HomeId,
    /// Of this one write, so that no two versions are the same.
    pub(crate) write: String,
    pub(crate) generation: Generation,
    /// The node that may open it.
    pub(crate) owner: String,
    /// Whether an opening of the owner's has it and did not let go.
    pub(crate) open: bool,
    /// The node that alone may open it from then on.
    pub(crate) offered_to: Option<String>,
    /// The node that may take it over once its owner is silent.
    pub(crate) standby: Option<String>,
    /// Whether the home was removed. Nobody opens it any more.
    pub(crate) retired: bool,
    /// Whether there was nothing of the home yet as it was claimed, and nothing
    /// of it is here since. A home that has no file and is not said to be new
    /// has lost it.
    pub(crate) fresh: bool,
    pub(crate) at: Option<Place>,
    pub(crate) base: Option<Base>,
    /// Which opening wrote each segment after `base`, up to `at`.
    pub(crate) runs: Vec<Run>,
}

/// By what right a node opens a home.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Right {
    /// It is the owner.
    Owns,
    /// The owner handed it over.
    Offered,
    /// It stands by, and was told that the owner is silent since the very
    /// version that is there.
    TakesOver,
}

impl Record {
    /// The first there is of a home.
    pub(crate) fn enrolled(
        home: HomeId,
        by: &Replica,
        generation: Generation,
        fresh: bool,
    ) -> Self {
        Self {
            home,
            write: String::new(),
            generation,
            owner: by.node.clone(),
            open: true,
            offered_to: None,
            standby: by.standby.clone(),
            retired: false,
            fresh,
            at: None,
            base: None,
            runs: Vec::new(),
        }
    }

    /// By what right `node` opens the home, whose record is of `version`, if
    /// it may. A copy that is being made keeps nobody from it: the one before
    /// is whole until another takes its place in the record.
    pub(crate) fn right(&self, node: &Replica, version: &str) -> Option<Right> {
        if self.retired {
            return None;
        }
        match &self.offered_to {
            Some(to) => (*to == node.node).then_some(Right::Offered),
            None if self.owner == node.node => Some(Right::Owns),
            None => {
                let stands_by = self.standby.as_ref() == Some(&node.node);
                let is_silent = node.takeover.as_deref() == Some(version);
                (stands_by && is_silent).then_some(Right::TakesOver)
            }
        }
    }

    /// The same for an opening of `by`, whose file goes on from `at`.
    pub(crate) fn opened(&self, by: &Replica, generation: Generation) -> Self {
        Self {
            at: self.at,
            base: self.base,
            runs: self.runs.clone(),
            ..Self::enrolled(self.home, by, generation, false)
        }
    }

    /// The same with the log at `at`, and on `base` if there is another.
    pub(crate) fn shipped(&self, at: Option<Place>, base: Option<Base>) -> Self {
        let mut next = self.clone();
        if let Some(to) = at.map(|at| at.seq) {
            let from = self.last() + 1;
            match next.runs.last_mut() {
                _ if to < from => {}
                Some(run) if run.generation == self.generation && run.to + 1 == from => run.to = to,
                _ => next.runs.push(Run {
                    generation: self.generation,
                    from,
                    to,
                }),
            }
            (next.at, next.fresh) = (at, false);
        }
        if let Some(base) = base {
            next.base = Some(base);
            next.runs.retain_mut(|run| {
                run.from = run.from.max(base.seq + 1);
                run.from <= run.to
            });
        }
        next
    }

    pub(crate) fn closed(&self) -> Self {
        Self {
            open: false,
            ..self.clone()
        }
    }

    /// The last segment there is.
    pub(crate) fn last(&self) -> u64 {
        self.at.map_or(0, |at| at.seq)
    }

    pub(crate) fn write(&self) -> Option<String> {
        let text = |text: &str| Value::Text(text.to_owned());
        let mut members = Members::from([
            ("home".to_owned(), text(self.home.as_str())),
            ("write".to_owned(), text(&self.write)),
            ("generation".to_owned(), self.generation.get().into()),
            ("owner".to_owned(), text(&self.owner)),
            ("open".to_owned(), Value::Bool(self.open)),
            ("retired".to_owned(), Value::Bool(self.retired)),
        ]);
        let named = [("offered_to", &self.offered_to), ("standby", &self.standby)];
        for (name, node) in named {
            if let Some(node) = node {
                members.insert(name.to_owned(), text(node));
            }
        }
        if self.fresh {
            members.insert("fresh".to_owned(), Value::Bool(true));
        }
        if let Some(at) = &self.at {
            let place = object([
                ("seq", at.seq.into()),
                ("chain", Value::Text(at.chain.to_string())),
                ("bytes", at.bytes.into()),
                ("generation", at.generation.get().into()),
                ("fence", at.fence.into()),
            ]);
            members.insert("at".to_owned(), place);
        }
        if let Some(base) = &self.base {
            let copy = object([
                ("seq", base.seq.into()),
                ("chain", Value::Text(base.chain.to_string())),
                ("bytes", base.bytes.into()),
                ("pieces", Value::Text(base.pieces.to_string())),
                ("made_at", base.made_at.into()),
            ]);
            members.insert("base".to_owned(), copy);
        }
        let runs = self.runs.iter().map(|run| {
            object([
                ("generation", run.generation.get().into()),
                ("from", run.from.into()),
                ("to", run.to.into()),
            ])
        });
        members.insert("runs".to_owned(), Value::List(runs.collect()));
        jcs::canonical(&Value::Object(members)).ok()
    }

    pub(crate) fn bytes(&self) -> usize {
        self.write().map_or(MAX_RECORD, |text| text.len())
    }

    /// The record `bytes` spell, in the one form there is of it. One that says
    /// something it could not have come to is none.
    pub(crate) fn read(bytes: &[u8]) -> Option<Self> {
        if bytes.len() > MAX_RECORD {
            return None;
        }
        let mut said = Said::of(json::read(bytes).ok()?)?;
        let record = Self {
            home: HomeId::parse(&said.text("home")?).ok()?,
            write: said.text("write")?,
            generation: said.generation("generation")?,
            owner: said.text("owner")?,
            open: said.bool("open")?,
            retired: said.bool("retired")?,
            fresh: said.may("fresh", |said, name| said.bool(name))?.is_some(),
            offered_to: said.may("offered_to", |said, name| said.text(name))?,
            standby: said.may("standby", |said, name| said.text(name))?,
            at: said.may("at", |said, name| {
                let mut at = Said::of(said.0.remove(name)?)?;
                Some(Place {
                    seq: at.number("seq")?,
                    chain: at.digest("chain")?,
                    bytes: at.number("bytes")?,
                    generation: at.generation("generation")?,
                    fence: at.number("fence")?,
                })
            })?,
            base: said.may("base", |said, name| {
                let mut base = Said::of(said.0.remove(name)?)?;
                Some(Base {
                    seq: base.number("seq")?,
                    chain: base.digest("chain")?,
                    bytes: base.number("bytes")?,
                    pieces: base.digest("pieces")?,
                    made_at: base.number("made_at")?,
                })
            })?,
            runs: {
                let runs = said.0.remove("runs")?;
                let run = |run: &Value| {
                    let mut run = Said::of(run.clone())?;
                    Some(Run {
                        generation: run.generation("generation")?,
                        from: run.number("from")?,
                        to: run.number("to")?,
                    })
                };
                runs.as_list()?.iter().map(run).collect::<Option<_>>()?
            },
        };
        let is_so_written = record.write()?.as_bytes() == bytes;
        (is_so_written && record.is_whole()).then_some(record)
    }

    /// Whether the log goes on from the copy to `at` without a gap, each
    /// opening's after the one before.
    fn is_whole(&self) -> bool {
        let named = [
            Some(&self.write),
            Some(&self.owner),
            self.offered_to.as_ref(),
            self.standby.as_ref(),
        ];
        let named = named.into_iter().flatten().all(|name| is_name(name));
        let mut last = self.base.map_or(0, |base| base.seq);
        let mut by = None;
        for run in &self.runs {
            // Without a copy the log begins wherever the one before ended.
            let begins = run.from == last + 1 || (last == 0 && self.base.is_none());
            if !begins || run.to < run.from || by.is_some_and(|by| by >= run.generation) {
                return false;
            }
            (last, by) = (run.to, Some(run.generation));
        }
        let ends = match self.at {
            Some(at) => at.seq == last && at.generation <= self.generation && !self.fresh,
            None => self.runs.is_empty() && self.base.is_none(),
        };
        named && ends && by.is_none_or(|by| by <= self.generation)
    }
}

/// Whether a node or a write may be called so: by what every reader spells in
/// the same way.
fn is_name(name: &str) -> bool {
    let is_in_one = |b: u8| b.is_ascii_alphanumeric() || b == b'-';
    (1..=64).contains(&name.len()) && name.bytes().all(is_in_one)
}

/// The members of an object, each taken once.
struct Said(Members);

impl Said {
    fn of(value: Value) -> Option<Self> {
        match value {
            Value::Object(members) => Some(Self(members)),
            _ => None,
        }
    }

    fn text(&mut self, name: &str) -> Option<String> {
        match self.0.remove(name)? {
            Value::Text(text) => Some(text),
            _ => None,
        }
    }

    fn number(&mut self, name: &str) -> Option<u64> {
        self.0.remove(name)?.as_integer()
    }

    fn bool(&mut self, name: &str) -> Option<bool> {
        self.0.remove(name)?.as_bool()
    }

    fn generation(&mut self, name: &str) -> Option<Generation> {
        Generation::new(self.number(name)?)
    }

    fn digest(&mut self, name: &str) -> Option<Digest> {
        Digest::parse(&self.text(name)?).ok()
    }

    /// A member that may be left out, which is not to be read wrong for that.
    fn may<T>(
        &mut self,
        name: &str,
        read: impl FnOnce(&mut Self, &str) -> Option<T>,
    ) -> Option<Option<T>> {
        if self.0.contains_key(name) {
            read(self, name).map(Some)
        } else {
            Some(None)
        }
    }
}

/// What the storage has of a home's claim.
pub(crate) enum Found {
    /// A record, and its version.
    There(Box<Record>, String),
    Missing,
    /// What is there is no record.
    Damaged,
    Unknown,
}

pub(crate) fn find(bucket: &Bucket) -> Found {
    match bucket.get(CLAIM, MAX_RECORD as u64) {
        Got::Is { bytes, version } => match Record::read(&bytes) {
            Some(record) => Found::There(Box::new(record), version),
            None => Found::Damaged,
        },
        Got::Missing => Found::Missing,
        Got::Unknown => Found::Unknown,
    }
}

/// Why the record is not as it was to be.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Unwritten {
    /// It is another's by now.
    Lost,
    /// It is not known. Asking again may settle it.
    Unsettled,
    /// The claim has reached the size limit for this write.
    TooLarge,
}

/// The record as this opening wrote it last.
pub(crate) struct Held {
    pub(crate) bucket: Bucket,
    pub(crate) record: Record,
    /// The version it is of. None before there is any.
    version: Option<String>,
    /// What was written since and nobody knows of, and when each write of it
    /// began. Each is this opening's own, and may be there by now or come to be.
    tried: Vec<(Record, u64)>,
}

/// What no other write of a record has.
fn nonce() -> String {
    let mut bytes = [0; 16];
    rustix::rand::getrandom(&mut bytes, rustix::rand::GetRandomFlags::empty())
        .expect("the kernel gives sixteen bytes once it has started");
    encode_hex(&bytes)
}

impl Held {
    /// Of the record as it was found, which is of `version`, or of one that is
    /// yet to be written for the first time.
    pub(crate) fn new(bucket: Bucket, record: Record, version: Option<String>) -> Self {
        Self {
            bucket,
            record,
            version,
            tried: Vec::new(),
        }
    }

    /// Has the record be `next`, by a write that begins at `asked`, and answers
    /// when the one began that it is there by.
    ///
    /// What is not known is never settled by a look alone: a write that is
    /// late would still land after it. So it is written again in the place of
    /// the same version, and of all that were only one can be there. That may
    /// be one from a while ago, and whoever stands by has seen it there for as
    /// long: so its own time is what counts, and not the one it was found at.
    pub(crate) fn write(&mut self, next: Record, asked: u64) -> Result<u64, Unwritten> {
        let next = Record {
            write: nonce(),
            ..next
        };
        let text = next
            .write()
            .filter(|_| next.is_whole())
            .ok_or(Unwritten::Unsettled)?;
        if text.len() > MAX_RECORD {
            return Err(Unwritten::TooLarge);
        }
        let when = self.version.as_deref().map_or(If::Absent, If::Is);
        match self.bucket.put(CLAIM, text.as_bytes(), when) {
            Put::Done(version) => {
                self.is(next, version);
                Ok(asked)
            }
            Put::Unknown => {
                self.tried.push((next, asked));
                Err(Unwritten::Unsettled)
            }
            Put::Unmet => match find(&self.bucket) {
                Found::There(record, version) => {
                    let record = *record;
                    let landed = self.tried.iter().find(|(tried, _)| *tried == record);
                    let began = landed.ok_or(Unwritten::Lost)?.1;
                    // One of these landed, and of the others none can any more.
                    // Where it is not what this was to say, that is written in
                    // its place.
                    let says = Record {
                        write: next.write.clone(),
                        ..record.clone()
                    };
                    self.is(record, version);
                    (says == next).then_some(began).ok_or(Unwritten::Unsettled)
                }
                // Whoever took it away or wrote over it is not this opening.
                Found::Missing if self.version.is_some() => Err(Unwritten::Lost),
                Found::Damaged => Err(Unwritten::Lost),
                Found::Missing | Found::Unknown => Err(Unwritten::Unsettled),
            },
        }
    }

    fn is(&mut self, record: Record, version: String) {
        (self.record, self.version) = (record, Some(version));
        self.tried.clear();
    }
}
