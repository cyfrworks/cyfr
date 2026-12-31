// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where the disk of each athanor is, as the home's own lists say.

use arca::{Record, Row, StoreError, Value};
use prima::AthanorId;
use prima::locus::attested::Vm;

use crate::rows::{HomeLooks, HomeRows};
use crate::tables::{
    ADD_DISK, ADD_DISK_LEFT, ATHANORS_AT_WORK, ATHANORS_THAT_RUN, DISK, DISKS_LEFT, DROP_DISK_LEFT,
    KEEPS_A_FOLDER, MORE_DISKS_LEFT, MOVE_DISK, SAY_DISK, SAY_DISK_ON,
};

const CORRUPT: StoreError = StoreError::Corrupt {
    statement: "opus_disks",
};

/// Where the disk of an athanor is.
pub(crate) struct Disk {
    /// The node of the hosting group, or none for the home's own Locus.
    pub(crate) node: Option<String>,
}

impl Record for Disk {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let node = match row.get("node_id")? {
            Value::Null => None,
            Value::Text(node) => Some(node.to_owned()),
            _ => return Err(CORRUPT),
        };
        Ok(Self { node })
    }
}

struct Count(i64);

impl Record for Count {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        row.integer("n").map(Self)
    }
}

/// A node that may have something which is nobody's.
pub(crate) struct Left {
    pub(crate) node: String,
    /// Another whenever something more was left there.
    rev: i64,
}

impl Record for Left {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            node: row.text("node_id")?.to_owned(),
            rev: row.integer("rev")?,
        })
    }
}

struct Athanor(AthanorId);

impl Record for Athanor {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let athanor = AthanorId::parse(row.text("athanor_id")?);
        athanor.map(Self).map_err(|_| CORRUPT)
    }
}

pub(crate) fn disk(home: &impl HomeLooks, athanor: AthanorId) -> Result<Option<Disk>, StoreError> {
    let athanor = athanor.to_string();
    home.look(DISK, [("athanor_id", Value::Text(&athanor))])
}

/// Whether a program of `athanor` keeps a folder.
fn keeps_a_folder(home: &impl HomeLooks, athanor: AthanorId) -> Result<bool, StoreError> {
    let athanor = athanor.to_string();
    let kept: Option<Count> = home.look(KEEPS_A_FOLDER, [("athanor_id", Value::Text(&athanor))])?;
    Ok(kept.is_some_and(|kept| kept.0 > 0))
}

/// Where whatever an athanor keeps is to be looked for.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Kept {
    /// On this node.
    There(String),
    /// With the home's own Locus.
    Here,
    /// Nothing ran yet of what it keeps, or it keeps nothing.
    Nowhere,
}

/// Where that of `athanor` is.
pub(super) fn kept(home: &impl HomeLooks, athanor: AthanorId) -> Result<Kept, StoreError> {
    Ok(match disk(home, athanor)? {
        Some(Disk {
            node: Some(node), ..
        }) => Kept::There(node),
        Some(_) if keeps_a_folder(home, athanor)? => Kept::Here,
        Some(_) | None => Kept::Nowhere,
    })
}

fn add(
    home: &impl HomeRows,
    athanor: AthanorId,
    node: Option<&str>,
    said: Option<&Vm>,
) -> Result<(), StoreError> {
    let athanor = athanor.to_string();
    let (disk, checkpoint) = vm(said)?;
    let row = [
        ("athanor_id", Value::Text(&athanor)),
        ("node_id", node.map_or(Value::Null, Value::Text)),
        ("disk_incarnation", disk),
        ("checkpoint_seq", checkpoint),
    ];
    home.run(ADD_DISK, row).map(drop)
}

fn vm(said: Option<&Vm>) -> Result<(Value<'_>, Value<'static>), StoreError> {
    let Some(vm) = said else {
        return Ok((Value::Null, Value::Null));
    };
    let checkpoint = i64::try_from(vm.checkpoint).map_err(|_| CORRUPT)?;
    Ok((Value::Text(vm.disk.as_str()), Value::Integer(checkpoint)))
}

/// How the disk of an athanor stands to the home's own Locus.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Own {
    /// It is written down to be there.
    Has,
    /// Nothing is written down, since the athanor keeps nothing.
    May,
    /// It is on a node.
    Never,
}

/// Writes down, before anything of `athanor` runs with the home's own Locus,
/// that whatever it keeps is there.
pub(super) fn is_here(home: &impl HomeRows, athanor: AthanorId) -> Result<Own, StoreError> {
    Ok(match disk(home, athanor)? {
        Some(Disk { node: Some(_), .. }) => Own::Never,
        Some(_) => Own::Has,
        None if keeps_a_folder(home, athanor)? => {
            add(home, athanor, None, None)?;
            Own::Has
        }
        None => Own::May,
    })
}

/// Writes down, before anything of `athanor` runs on `node`, that its disk is
/// there from now on. False where whatever it keeps is somewhere else.
pub(crate) fn is_on(
    home: &impl HomeRows,
    athanor: AthanorId,
    node: &str,
) -> Result<bool, StoreError> {
    match kept(home, athanor)? {
        Kept::There(there) => Ok(there == node),
        Kept::Here => Ok(false),
        Kept::Nowhere => {
            let athanor_id = athanor.to_string();
            let moved = [
                ("node_id", Value::Text(node)),
                ("athanor_id", Value::Text(&athanor_id)),
            ];
            if home.run(MOVE_DISK, moved)?.0 == 0 {
                add(home, athanor, Some(node), None)?;
            }
            Ok(true)
        }
    }
}

/// The disk of `athanor` is what `vm` says, for whatever begins there now. False,
/// and nothing is written, where it is the disk it was and has gone back.
pub(crate) fn begins_with(
    home: &impl HomeRows,
    athanor: AthanorId,
    vm: &Vm,
) -> Result<bool, StoreError> {
    if says(home, SAY_DISK, athanor, vm)? {
        return Ok(true);
    }
    if disk(home, athanor)?.is_some() {
        return Ok(false);
    }
    add(home, athanor, None, Some(vm))?;
    Ok(true)
}

/// The same for what goes on there. False, and nothing is written, where the
/// disk is another than it was, or has gone back.
pub(crate) fn goes_on_with(
    home: &impl HomeRows,
    athanor: AthanorId,
    vm: &Vm,
) -> Result<bool, StoreError> {
    says(home, SAY_DISK_ON, athanor, vm)
}

fn says(
    home: &impl HomeRows,
    statement: &'static arca::Change<crate::tables::OpusTables>,
    athanor: AthanorId,
    said: &Vm,
) -> Result<bool, StoreError> {
    let athanor = athanor.to_string();
    let (disk, checkpoint) = vm(Some(said))?;
    let now = [
        ("disk_incarnation", disk),
        ("checkpoint_seq", checkpoint),
        ("athanor_id", Value::Text(&athanor)),
    ];
    Ok(home.run(statement, now)?.0 > 0)
}

/// Something of `athanor`'s is nobody's from here on. Where that is on a node,
/// the node is owed its removal.
pub(crate) fn leaves(home: &impl HomeRows, athanor: AthanorId) -> Result<(), StoreError> {
    let Some(node) = disk(home, athanor)?.and_then(|disk| disk.node) else {
        return Ok(());
    };
    let of = || [("node_id", Value::Text(&node))];
    if home.run(MORE_DISKS_LEFT, of())?.0 == 0 {
        home.run(ADD_DISK_LEFT, of())?;
    }
    Ok(())
}

/// The nodes that may have something which is nobody's.
pub(crate) fn left(home: &impl HomeLooks) -> Result<Vec<Left>, StoreError> {
    home.looks(DISKS_LEFT, ())
}

/// The node `left` names has nothing of what was nobody's as that was read. False
/// where more was left there since, which it may have still.
pub(crate) fn is_clear(home: &impl HomeRows, left: &Left) -> Result<bool, StoreError> {
    let of = [
        ("node_id", Value::Text(&left.node)),
        ("rev", Value::Integer(left.rev)),
    ];
    Ok(home.run(DROP_DISK_LEFT, of)?.0 > 0)
}

/// Every athanor of which a program goes on or is still to be ended, and, for
/// `runs`, of which a run is.
pub(super) fn at_work(home: &impl HomeLooks, runs: bool) -> Result<Vec<AthanorId>, StoreError> {
    let mut all: Vec<Athanor> = home.looks(ATHANORS_AT_WORK, ())?;
    if runs {
        all.extend(home.looks::<Athanor>(ATHANORS_THAT_RUN, ())?);
    }
    Ok(all.into_iter().map(|it| it.0).collect())
}
