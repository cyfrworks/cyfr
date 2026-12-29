// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is asked of a home by whoever does not serve it: who has it, that it
//! was put back from a snapshot, and whether it is whole. Nothing here raises
//! its generation: that a file is older than one that was served is for the
//! opening that would serve it to find.

use std::path::Path;
use std::sync::Arc;

use prima::digest::Digest;
use prima::{Activation, Generation, HomeId, Mark, RestoreId, ScopeId};
use rusqlite::params;

use crate::db::{Db, Site};
use crate::disk::{self, Lock};
use crate::domain::DomainSpec;
use crate::engine::{here, read_back, unsigned};
use crate::error::StoreError;
use crate::guard::{Names, owner};
use crate::objects::Objects;
use crate::open::{self, Fault, Terms};
use crate::points::Point;
use crate::replica::Replica;
use crate::schema::{self, Problem};
use crate::sql;
use crate::store::{OpenError, Opening, Store, WallTime};

/// The opening that has a home, as the home's file says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Holder {
    pub activation: Activation,
    /// None of one that has a home aside which nobody served yet.
    pub generation: Option<Generation>,
    /// Of which release it is.
    pub release: String,
    /// Which start of which machine it runs in.
    pub boot_id: String,
    /// How long it has the home without renewing.
    pub until: WallTime,
}

/// Which schema a home of `domains` has: a digest of every migration there
/// is, in their order. Two releases that say the same open each other's
/// files.
pub fn schema_fingerprint(domains: &[DomainSpec]) -> String {
    let each = schema::migrations(domains).map(|(domain, number, migration)| {
        let digest = schema::digest(migration);
        format!("{domain}\n{number}\n{digest}\n")
    });
    Digest::of(each.collect::<String>().as_bytes()).hex()
}

impl Store {
    /// Who has `home`, in `folder`, open. Nothing is written and nothing is
    /// waited for: one that was killed has it until its lease runs out, as
    /// far as anybody can tell who does not take the home's lock. Nobody has
    /// a home that has no file.
    pub fn holder(folder: &Path, home: HomeId) -> Result<Option<Holder>, OpenError> {
        holder(folder, &Self::terms(home, None, &[])?)
    }

    /// Has the file of `home`, in `folder`, say that it was put back from a
    /// snapshot, and answers which restore that is. Its next opening suspends
    /// the authority it carries (`FileStanding::RestoreDeclared`). Another
    /// declaration takes the place of one that no opening has seen yet.
    ///
    /// It is refused while anybody has the home. One that is kept in object
    /// storage as well is not claimed for this: its next opening is, and what a
    /// restore is declared of begins a history of its own there.
    pub fn declare_restore(
        folder: &Path,
        home: HomeId,
        domains: &'static [DomainSpec],
    ) -> Result<RestoreId, OpenError> {
        declare(folder, &Self::terms(home, None, domains)?)
    }

    /// Finds the file of `home`, in `folder`, whole, and as this release has
    /// it or an earlier one had: its pages, its migrations and the tables they
    /// make, what its rows refer to, and the bytes of every blob. Nothing is
    /// written. It is refused while anybody has the home.
    pub fn check(
        folder: &Path,
        home: HomeId,
        domains: &'static [DomainSpec],
    ) -> Result<(), OpenError> {
        Ok(check(folder, &Self::terms(home, None, domains)?)?)
    }

    /// Opens `home` for whoever changes it while nobody serves it. It keeps the
    /// generation the file has: one that rose here could hide that the file is
    /// old. A file that is made here has none, and is refused as one that is
    /// not there is where the home was served before.
    ///
    /// It is refused while anybody has the home, however long ago they last
    /// renewed, and while a restore of it is declared.
    ///
    /// A home that is kept in object storage as well is claimed there first,
    /// by `replica`, as `open` does: what is changed here is of the one history
    /// it has, and no other node has the home meanwhile. Its generation is the
    /// claim's then, which rises: so whoever has it aside asks its teller for
    /// the `floor`, as whoever serves it does, and an old one is refused.
    pub async fn open_aside(
        folder: &Path,
        home: HomeId,
        floor: Option<Mark>,
        domains: &'static [DomainSpec],
        replica: Option<&Replica>,
    ) -> Result<Opening, OpenError> {
        let terms = Terms {
            serves: false,
            replica: replica.cloned(),
            ..Self::terms(home, floor, domains)?
        };
        Self::open_by(folder.to_owned(), terms).await
    }
}

fn corrupt(statement: &'static str) -> OpenError {
    OpenError::Failed(StoreError::Corrupt { statement })
}

pub(crate) fn holder(place: &Path, terms: &Terms<'_>) -> Result<Option<Holder>, OpenError> {
    let path = place.join("home.db");
    let read = || {
        if !disk::is_there(&path).map_err(|why| terms.unwritable(why))? {
            return Ok(None);
        }
        let site = open::site(&path);
        let lay_still = matches!(site, Site::Still(_));
        let db = Db::open(site, Arc::new(Names::of(&[]))).map_err(terms.stopped("open"))?;
        let found = open::found(&db, terms)?;
        let release = "SELECT release FROM leases WHERE id = 1";
        let release = db.row(release, [], |row| row.get::<_, String>(0));
        let release = release.map_err(terms.stopped("leases"));
        // Whoever opened it meanwhile was writing what was read as it lay.
        if lay_still && matches!(open::site(&path), Site::Snapshot(_)) {
            return Err(OpenError::Held);
        }
        let here = here(&*terms.machine, false);
        let lease = found.map(|found| found.lease);
        let lease = lease.filter(|lease| !lease.is_free(&here));
        Ok(lease.zip(release?).and_then(|(lease, release)| {
            Some(Holder {
                activation: lease.holder?,
                generation: lease.generation,
                release,
                boot_id: lease.boot_id,
                until: WallTime(lease.expires_wall_ms),
            })
        }))
    };
    match read() {
        // It has a journal by now, and is read by that.
        Err(OpenError::Held | OpenError::Failed(StoreError::Corrupt { .. }))
            if matches!(open::site(&path), Site::Snapshot(_)) =>
        {
            read()
        }
        read => read,
    }
}

/// The lock of the home in `place`, which nobody has open, and what its file
/// is. A home that has none is refused: there is nothing to say of it.
fn alone<'p>(
    place: &Path,
    path: &'p Path,
    terms: &Terms<'_>,
) -> Result<(Lock, Site<'p>), OpenError> {
    let unwritable = |why| terms.unwritable(why);
    if !disk::is_there(path).map_err(unwritable)? {
        return Err(OpenError::Absent);
    }
    if !open::is_shut(place).map_err(unwritable)? {
        return Err(OpenError::Exposed);
    }
    let lock = Lock::of(place).map_err(unwritable)?;
    if !lock.holds() {
        return Err(OpenError::Held);
    }
    Ok((lock, open::site(path)))
}

/// Fails unless `db` is this home's and nobody else's by its lease, and has
/// no migration this release does not.
fn is_ours(db: &Db, terms: &Terms<'_>) -> Result<Option<Generation>, OpenError> {
    let found = open::found(db, terms)?.ok_or(OpenError::Absent)?;
    if !found.lease.is_free(&here(&*terms.machine, true)) {
        return Err(OpenError::Held);
    }
    open::known(db, terms)?;
    Ok(found.lease.generation)
}

pub(crate) fn declare(place: &Path, terms: &Terms<'_>) -> Result<RestoreId, OpenError> {
    let path = place.join("home.db");
    let (lock, look) = alone(place, &path, terms)?;
    let names = Arc::new(Names::of(terms.domains));
    // Nothing is written to a file that is refused.
    let db = Db::open(look, names.clone()).map_err(terms.stopped("open"))?;
    is_ours(&db, terms)?;
    drop(db);
    // A snapshot has what the home kept free for this.
    open::eased(place, terms, &lock).map_err(|why| terms.unwritable(why))?;
    let db = Db::open(Site::File(&path), names).map_err(terms.stopped("open"))?;
    let begun = db.run("BEGIN IMMEDIATE", []);
    begun.map_err(terms.stopped("begin"))?;
    let declared = is_ours(&db, terms).and_then(|generation| {
        let id = RestoreId::mint(terms.machine.wall().0, (terms.random)(generation));
        let declares = "UPDATE server_meta SET restore_marker = ? WHERE id = 1";
        let declared = db.run(declares, [id.to_string()]);
        declared.map_err(terms.stopped("server_meta"))?;
        db.commit(Point::Declare).map_err(terms.stopped("commit"))?;
        Ok(id)
    });
    if declared.is_err() && db.in_transaction() {
        let _ = db.run("ROLLBACK", []);
    }
    declared
}

pub(crate) fn check(place: &Path, terms: &Terms<'_>) -> Result<(), Fault> {
    let path = place.join("home.db");
    let (_lock, look) = alone(place, &path, terms)?;
    let db = Db::open(look, Arc::new(Names::of(terms.domains))).map_err(terms.stopped("open"))?;
    is_ours(&db, terms)?;
    let stopped = |step| terms.stopped(step);
    let says = db.rows("PRAGMA integrity_check", [], |row| row.get::<_, String>(0));
    if says.map_err(stopped("integrity_check"))? != ["ok"] {
        return Err(corrupt("integrity_check").into());
    }
    let dangling = db.row("PRAGMA foreign_key_check", [], |_| Ok(()));
    if dangling.map_err(stopped("foreign_key_check"))?.is_some() {
        return Err(corrupt("foreign_key_check").into());
    }
    let pending = schema::pending(&db, terms.domains).map_err(stopped("migrations"))?;
    schema::as_made(&db, terms.domains, &pending)?;
    blobs(&db, place, terms)
}

/// Fails unless each blob that somebody holds is there, whole, and each one a
/// row refers to is held for it.
fn blobs(db: &Db, place: &Path, terms: &Terms<'_>) -> Result<(), Fault> {
    // A file of an earlier release has other tables, until it is opened.
    let has = |table: &str, columns: &[&str]| {
        let there = schema::columns(db, table).map_err(terms.stopped("sqlite_schema"))?;
        let mut wanted = columns.iter();
        Ok::<_, Fault>(wanted.all(|column| there.iter().any(|it| it.name == *column)))
    };
    if !has("blobs", &["digest"])? {
        return Ok(());
    }
    let live = "SELECT DISTINCT scope_id, digest, size FROM blobs WHERE state = 'live'";
    let live = db.rows(live, [], |row| {
        let scope = read_back(ScopeId::parse(&row.get::<_, String>(0)?))?;
        let digest = read_back(Digest::parse(&row.get::<_, String>(1)?))?;
        Ok(((scope, digest), unsigned(row, 2)?))
    });
    let objects = Objects::Folder(place.join("blobs"));
    for (object, size) in live.map_err(terms.stopped("blobs"))? {
        let whole = objects
            .get(&object)
            .is_ok_and(|bytes| bytes.len() as u64 == size && Digest::of(&bytes) == object.1);
        if !whole {
            return Err(corrupt("blobs").into());
        }
    }
    for domain in terms.domains {
        for blob in domain.blobs {
            let table = domain.tables.iter().find(|it| it.name == blob.table);
            let Some(owner) = table.and_then(|table| owner(table.scope)) else {
                continue;
            };
            if !has(blob.table, &[owner, blob.digest, blob.holder])? {
                continue;
            }
            let [table, owner, digest, holder] =
                [blob.table, owner, blob.digest, blob.holder].map(sql::name);
            let lost = format!(
                "SELECT 1 FROM main.{table} AS had WHERE had.{digest} IS NOT NULL AND NOT EXISTS \
                 (SELECT 1 FROM main.blobs WHERE scope_id = had.{owner} AND digest = had.{digest} \
                 AND held_by = had.{holder} AND state = 'live') LIMIT 1"
            );
            let lost = db.row(&lost, params![], |_| Ok(()));
            let lost = lost.map_err(|why| Problem::new(blob.table, why))?;
            if lost.is_some() {
                let why = format!("{} is of a blob that nobody holds for it", blob.digest);
                return Err(Problem::new(blob.table, why).into());
            }
        }
    }
    Ok(())
}
