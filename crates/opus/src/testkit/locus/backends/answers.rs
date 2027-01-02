// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The backends service's answers as it writes them, for its stand-in: the
//! client's half of the wire only reads them.

use prima::b64;
use prima::json::{self, Value, object};
use prima::locus::pool::Held;

use crate::locus::backends::VERSION;
use crate::locus::backends::answer::{
    Attested, Closed, DiskAnswer, Disks, Ended, Greeting, Opened, OwnerReport, PacksHeld,
    PacksTaken, ProgramReport, Reading, Refused, Released, Renewal, Reported, RetiredHome,
    Statuses, Synced, Written,
};

/// An answer, as its members beside the version.
pub(crate) trait Told {
    fn members(&self) -> Vec<(&'static str, Value)>;

    fn body(&self) -> String {
        let mut members = self.members();
        members.push(("version", VERSION.into()));
        json::write(&all(members))
    }
}

fn all(members: Vec<(&'static str, Value)>) -> Value {
    let named = members.into_iter();
    Value::Object(named.map(|(name, it)| (name.to_owned(), it)).collect())
}

fn list<T>(items: &[T], write: impl Fn(&T) -> Value) -> Value {
    Value::List(items.iter().map(write).collect())
}

/// The service is there, and speaks this version of the wire.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Healthy;

impl Told for Healthy {
    fn members(&self) -> Vec<(&'static str, Value)> {
        Vec::new()
    }
}

impl Told for Greeting {
    fn members(&self) -> Vec<(&'static str, Value)> {
        let pool = object([
            ("size", self.pool.size.into()),
            ("free", self.pool.free.into()),
        ]);
        let recipient = object([
            ("public_key", self.recipient.key.public_key.as_str().into()),
            ("service", self.recipient.service.as_str().into()),
            ("signature", self.recipient.key.signature.as_str().into()),
        ]);
        vec![
            ("boot", self.boot.as_str().into()),
            ("pool", pool),
            ("recipient", recipient),
        ]
    }
}

impl Told for Released {
    fn members(&self) -> Vec<(&'static str, Value)> {
        let released = list(&self.0, |it| {
            let mut members = it.owner.members();
            members.insert("g".to_owned(), it.generation.into());
            members.insert("e".to_owned(), it.epoch.into());
            Value::Object(members)
        });
        vec![("released", released)]
    }
}

impl Told for Synced {
    fn members(&self) -> Vec<(&'static str, Value)> {
        let programs = list(&self.programs, |it| {
            object([
                ("name", it.name.as_str().into()),
                ("status", it.state.name().into()),
            ])
        });
        vec![("status", self.state.name().into()), ("programs", programs)]
    }
}

impl Told for Renewal {
    fn members(&self) -> Vec<(&'static str, Value)> {
        let renewed = list(&self.renewed, |(of, state)| {
            let mut members = of.members();
            members.insert("state".to_owned(), state.name().into());
            Value::Object(members)
        });
        let unknown = list(&self.unknown, |of| Value::Object(of.members()));
        vec![("renewed", renewed), ("unknown", unknown)]
    }
}

fn program(report: &ProgramReport) -> Value {
    let mut members = vec![
        ("name", report.name.as_str().into()),
        ("status", report.state.name().into()),
        ("restarts", report.restarts.into()),
        ("over_cap", Value::Bool(report.over_cap)),
        ("sessions", report.sessions.into()),
    ];
    members.extend(report.error.as_deref().map(|it| ("error", it.into())));
    members.extend(report.home_bytes.map(|it| ("home_bytes", it.into())));
    members.extend(match &report.errors {
        Reported::Scratch { stderr_tail } => [
            ("home", "scratch".into()),
            ("stderr_tail", stderr_tail.as_str().into()),
        ],
        Reported::Kept { stderr_bytes } => [
            ("home", "kept".into()),
            ("stderr_bytes", (*stderr_bytes).into()),
        ],
    });
    all(members)
}

fn owner(report: &OwnerReport) -> Value {
    let mut members = report.of.owner.members();
    for (name, value) in [
        ("g", report.of.generation.into()),
        ("e", report.of.epoch.into()),
        ("state", report.state.name().into()),
        ("lease_ms_left", report.lease_ms_left.into()),
        ("programs", list(&report.programs, program)),
    ] {
        members.insert(name.to_owned(), value);
    }
    if let Some(vm) = &report.vm {
        members.insert("vm".to_owned(), attested(vm));
    }
    Value::Object(members)
}

fn attested(said: &Attested) -> Value {
    object([
        ("disk_incarnation", said.vm.disk.as_str().into()),
        ("checkpoint_seq", said.vm.checkpoint.into()),
        ("vm_id", said.vm.id.as_str().into()),
        ("signature", said.signature.as_str().into()),
    ])
}

impl Told for Statuses {
    fn members(&self) -> Vec<(&'static str, Value)> {
        vec![("owners", list(&self.0, owner))]
    }
}

impl Told for RetiredHome {
    fn members(&self) -> Vec<(&'static str, Value)> {
        vec![("home_id", self.home_id.as_str().into())]
    }
}

impl Told for Disks {
    fn members(&self) -> Vec<(&'static str, Value)> {
        let disks = list(&self.0, |it| {
            object([
                ("athanor", it.athanor.as_str().into()),
                ("home_ids", list(&it.home_ids, |id| id.as_str().into())),
            ])
        });
        vec![("disks", disks)]
    }
}

impl Told for DiskAnswer {
    fn members(&self) -> Vec<(&'static str, Value)> {
        vec![
            ("athanor", self.athanor.as_str().into()),
            ("state", self.state.name().into()),
        ]
    }
}

impl Told for Opened {
    fn members(&self) -> Vec<(&'static str, Value)> {
        let mut members = vec![
            (
                "status",
                if self.is_over { "ended" } else { "running" }.into(),
            ),
            ("session", self.session.as_str().into()),
            ("resumed", Value::Bool(self.resumed)),
        ];
        members.extend(self.vm.as_ref().map(|it| ("vm", attested(it))));
        members
    }
}

impl Told for Written {
    fn members(&self) -> Vec<(&'static str, Value)> {
        let (status, ended_by) = match self {
            Self::Running => ("running", None),
            Self::Ended(ended_by) => ("ended", *ended_by),
        };
        let mut members = vec![("status", status.into())];
        members.extend(ended_by.map(|it| ("ended_by", it.name().into())));
        members
    }
}

fn reading<T>(
    reading: &Reading<T>,
    named: &'static str,
    of: &'static str,
    write: impl Fn(&T) -> Value,
) -> Vec<(&'static str, Value)> {
    let entries = list(&reading.entries, |entry| {
        object([("seq", entry.seq.into()), (of, write(&entry.of))])
    });
    let mut members = vec![
        (named, entries),
        ("dropped", reading.dropped.into()),
        ("running", Value::Bool(reading.ended.is_none())),
    ];
    if !reading.refused_hosts.is_empty() {
        let hosts = list(&reading.refused_hosts, |it| {
            object([
                ("host", it.host.as_str().into()),
                ("reason", it.reason.name().into()),
            ])
        });
        members.push(("refused_hosts", hosts));
    }
    if let Some(Ended {
        exit_code,
        ended_by,
        errors,
    }) = &reading.ended
    {
        members.extend(exit_code.map(|it| ("exit_code", u64::from(it).into())));
        members.extend(ended_by.map(|it| ("ended_by", it.name().into())));
        members.extend(errors.as_ref().map(|it| match it {
            Reported::Scratch { stderr_tail } => ("stderr_tail", stderr_tail.as_str().into()),
            Reported::Kept { stderr_bytes } => ("stderr_bytes", (*stderr_bytes).into()),
        }));
    }
    members
}

impl Told for Reading<String> {
    fn members(&self) -> Vec<(&'static str, Value)> {
        reading(self, "lines", "text", |line| line.as_str().into())
    }
}

impl Told for Reading<Vec<u8>> {
    fn members(&self) -> Vec<(&'static str, Value)> {
        reading(self, "chunks", "bytes", |chunk| {
            Value::Text(b64::encode(chunk))
        })
    }
}

impl Told for PacksHeld {
    fn members(&self) -> Vec<(&'static str, Value)> {
        match self {
            Self::Missing => vec![("state", "missing".into())],
            Self::Held(digest) => vec![
                ("state", "held".into()),
                ("digest", Value::Text(digest.to_string())),
            ],
        }
    }
}

impl Told for PacksTaken {
    fn members(&self) -> Vec<(&'static str, Value)> {
        match self {
            Self::Taken => vec![("state", "taken".into())],
            Self::Held(digest) => PacksHeld::Held(*digest).members(),
        }
    }
}

impl Told for Closed {
    fn members(&self) -> Vec<(&'static str, Value)> {
        vec![("status", "closed".into())]
    }
}

fn held(held: &Held) -> Value {
    let mine = list(&held.mine, |holding| {
        let mut members = vec![
            ("kind", holding.kind.name().into()),
            ("bytes", holding.bytes.into()),
        ];
        members.extend(holding.subject.as_deref().map(|it| ("subject", it.into())));
        all(members)
    });
    object([
        ("need", held.need.into()),
        ("free", held.free.into()),
        ("mine", mine),
        ("others_bytes", held.others_bytes.into()),
    ])
}

impl Told for Refused {
    fn members(&self) -> Vec<(&'static str, Value)> {
        let mut members = vec![("error", self.code.name().into())];
        members.extend(self.held.as_ref().map(|it| ("held", held(it))));
        members
    }
}
