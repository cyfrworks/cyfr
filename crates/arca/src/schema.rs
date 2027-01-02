// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The tables of a home: Arca's own, those its domains' migrations make,
//! and what Arca makes after a table that is there.

use std::collections::{BTreeMap, BTreeSet};

use prima::digest::Digest;
use rusqlite::params;

use crate::db::{Db, Site};
use crate::domain::{BlobColumn, DomainSpec, Migration, SearchIndex, Table, TableScope};
use crate::guard::{Mode, OWN, SCOPE, SHADOWS, owner};
use crate::sql;

/// What Arca's own migrations are recorded as.
pub(crate) const ARCA: &str = "arca_";
pub(crate) const ARCA_MIGRATIONS: &[Migration] = &[
    Migration {
        name: "0001_arca",
        sql: include_str!("schema/0001_arca.sql"),
    },
    Migration {
        name: "0002_blobs",
        sql: include_str!("schema/0002_blobs.sql"),
    },
    Migration {
        name: "0003_outbox_age",
        sql: include_str!("schema/0003_outbox_age.sql"),
    },
    Migration {
        name: "0004_blob_pieces",
        sql: include_str!("schema/0004_blob_pieces.sql"),
    },
    Migration {
        name: "0005_given_up",
        sql: include_str!("schema/0005_given_up.sql"),
    },
    Migration {
        name: "0006_room_in_memory",
        sql: include_str!("schema/0006_room_in_memory.sql"),
    },
];
/// The tables they make.
pub(crate) const ARCA_TABLES: &[&str] = &[
    "blobs",
    "leases",
    "migrations",
    "outbox",
    "outbox_again",
    "outbox_log",
    "server_meta",
];

/// The release that writes a row.
pub(crate) const RELEASE: &str = env!("CARGO_PKG_VERSION");

/// What a domain declared that a home cannot be opened with.
#[derive(Debug)]
pub(crate) struct Problem {
    /// The table, statement or migration it is about.
    pub(crate) of: &'static str,
    pub(crate) why: String,
}

impl Problem {
    pub(crate) fn new(of: &'static str, why: impl ToString) -> Self {
        let why = why.to_string();
        Self { of, why }
    }
}

/// The number a migration's name begins with.
fn place(migration: &Migration) -> Option<i64> {
    let (digits, rest) = migration.name.split_at_checked(4)?;
    (rest.starts_with('_') && digits.bytes().all(|it| it.is_ascii_digit()))
        .then(|| digits.parse().ok())?
}

/// Every migration of a home, Arca's first and then each domain's after
/// those it refers to.
pub(crate) fn migrations(
    domains: &[DomainSpec],
) -> impl Iterator<Item = (&'static str, i64, &'static Migration)> {
    let own = std::iter::once((ARCA, ARCA_MIGRATIONS));
    let theirs = domains
        .iter()
        .map(|domain| (domain.prefix, domain.migrations));
    own.chain(theirs).flat_map(|(prefix, migrations)| {
        (1..)
            .zip(migrations)
            .map(move |(at, migration)| (prefix, at, migration))
    })
}

/// Fails unless the domains stand in the order of their layers, each once.
pub(crate) fn ordered(domains: &[DomainSpec]) -> Result<(), Problem> {
    let mut before = BTreeSet::new();
    for domain in domains {
        let of = domain.prefix;
        if !of.ends_with('_') || [ARCA, OWN, "sqlite_"].iter().any(|it| of.starts_with(it)) {
            return Err(Problem::new(of, "is no prefix of a domain"));
        }
        if let Some(needed) = domain.after.iter().find(|needed| !before.contains(*needed)) {
            return Err(Problem::new(
                of,
                format!("{needed} does not come before it"),
            ));
        }
        if !before.insert(of) {
            return Err(Problem::new(of, "is there twice"));
        }
    }
    Ok(())
}

/// Fails unless every migration is numbered by its place in its domain.
pub(crate) fn numbered(domains: &[DomainSpec]) -> Result<(), Problem> {
    for (_, at, migration) in migrations(domains) {
        if place(migration) != Some(at) {
            let why = format!("is the {at}. of its domain, and is not numbered so");
            return Err(Problem::new(migration.name, why));
        }
    }
    Ok(())
}

pub(crate) fn digest(migration: &Migration) -> String {
    Digest::of(migration.sql.as_bytes()).to_string()
}

/// A migration `db` had that this release does not have, by its domain and
/// its number.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Strange {
    pub(crate) domain: String,
    pub(crate) name: String,
    /// Whether this release has another by that number.
    pub(crate) changed: bool,
}

/// The first of those.
pub(crate) fn strange(db: &Db, domains: &[DomainSpec]) -> rusqlite::Result<Option<Strange>> {
    let known: BTreeMap<_, _> = migrations(domains)
        .map(|(domain, number, migration)| ((domain.to_owned(), number), migration))
        .collect();
    let had = db.rows(
        "SELECT domain, number, digest FROM migrations ORDER BY domain, number",
        [],
        |row| Ok(((row.get(0)?, row.get(1)?), row.get::<_, String>(2)?)),
    )?;
    let mut strange = had.into_iter().filter_map(|(key, had)| {
        let known = known.get(&key).map(|migration| digest(migration));
        let changed = known.is_some();
        (known != Some(had)).then(|| Strange {
            domain: key.0,
            name: format!("{:04}", key.1),
            changed,
        })
    });
    Ok(strange.next())
}

/// Which of the home's migrations `db` has not had, in their order.
pub(crate) fn pending(
    db: &Db,
    domains: &[DomainSpec],
) -> rusqlite::Result<Vec<(&'static str, i64, &'static Migration)>> {
    let had: BTreeSet<(String, i64)> = db
        .rows("SELECT domain, number FROM migrations", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })?
        .into_iter()
        .collect();
    let left = migrations(domains)
        .filter(|(domain, number, _)| !had.contains(&((*domain).to_owned(), *number)));
    Ok(left.collect())
}

/// Every table, index and trigger there is, by its kind and its name, and what
/// the text says that made it: its columns and every key and constraint. What
/// Arca makes again by itself is not among them (`index`).
fn made(db: &Db) -> rusqlite::Result<BTreeMap<String, Vec<String>>> {
    let indexes = indexes(db)?;
    let own = |kind: &str, name: &str| {
        let is_part = |rest: &str| {
            let shadow = rest.strip_prefix('_');
            rest.is_empty()
                || TRIGGERS.contains(&rest)
                || shadow.is_some_and(|it| SHADOWS.contains(&it))
        };
        let mut parts = indexes
            .iter()
            .filter_map(|index| name.strip_prefix(&**index));
        kind == "index" && name.starts_with(HELD) || parts.any(is_part)
    };
    let there = "SELECT type, name, sql FROM main.sqlite_schema \
                 WHERE name NOT LIKE 'sqlite\\_%' ESCAPE '\\'";
    let there = db.rows(there, [], |row| {
        let [kind, name, made] = [row.get::<_, String>(0)?, row.get(1)?, row.get(2)?];
        Ok((kind, name, made))
    })?;
    let there = there.into_iter().filter(|(kind, name, _)| !own(kind, name));
    let there = there.map(|(kind, name, made)| (format!("{kind} {name}"), sql::spelled(&made)));
    Ok(there.collect())
}

/// Fails unless `db`, which has not had `pending`, is as the migrations it
/// says it had make it, whether they are all there are or those of an earlier
/// release: the first ones of each domain, and nothing that is there or is
/// not but by them.
pub(crate) fn as_made(
    db: &Db,
    domains: &[DomainSpec],
    pending: &[(&'static str, i64, &'static Migration)],
) -> Result<(), Problem> {
    let unread = |why| Problem::new("migrations", why);
    let left = |of: &str, at: i64| {
        pending
            .iter()
            .any(|(domain, number, _)| (*domain, *number) == (of, at))
    };
    let alike = Db::open(Site::Memory, db.names.clone()).map_err(unread)?;
    for (domain, at, migration) in migrations(domains) {
        if left(domain, at) {
            continue;
        }
        if left(domain, at - 1) {
            return Err(Problem::new(
                migration.name,
                "was run, and the one before it was not",
            ));
        }
        let ran = migrate(&alike, (domain, at, migration), 0);
        ran.map_err(|why| Problem::new(migration.name, why))?;
    }
    let (is, was) = (made(db).map_err(unread)?, made(&alike).map_err(unread)?);
    for what in is.keys().chain(was.keys()) {
        let how = match (is.get(what), was.get(what)) {
            (Some(one), Some(other)) if one == other => continue,
            (Some(_), Some(_)) => "is not as the migrations it had make it",
            (Some(_), None) => "is there, and no migration it had makes it",
            (None, _) => "is not there, and a migration it had makes it",
        };
        return Err(Problem::new("migrations", format!("{what} {how}")));
    }
    Ok(())
}

/// Runs one migration and records it, in the transaction that is open.
pub(crate) fn migrate(
    db: &Db,
    (domain, at, migration): (&'static str, i64, &'static Migration),
    now: u64,
) -> rusqlite::Result<()> {
    if domain == ARCA {
        db.batch(migration.sql)?;
    } else {
        db.under(Mode::Migration(domain), None, |conn| {
            conn.execute_batch(migration.sql)
        })?;
    }
    db.run(
        "INSERT INTO migrations (domain, number, digest, release, at) VALUES (?, ?, ?, ?, ?)",
        params![domain, at, digest(migration), RELEASE, number(now)?],
    )?;
    Ok(())
}

/// A number as SQLite keeps one. One it cannot keep is refused: another in
/// its place would be a different time, revision or generation.
pub(crate) fn number(value: u64) -> rusqlite::Result<i64> {
    i64::try_from(value).map_err(|why| rusqlite::Error::ToSqlConversionFailure(why.into()))
}

/// One column of a table that is there.
#[derive(Debug, Clone)]
pub(crate) struct Column {
    pub(crate) name: String,
    pub(crate) kind: String,
    pub(crate) not_null: bool,
    /// Its place in the primary key, from 1, or 0.
    pub(crate) key: i64,
    /// Computed by SQLite from the others.
    #[cfg_attr(
        not(feature = "testkit"),
        expect(dead_code, reason = "what fills a table asks")
    )]
    pub(crate) computed: bool,
}

pub(crate) fn columns(db: &Db, table: &str) -> rusqlite::Result<Vec<Column>> {
    db.rows(
        "SELECT name, type, pk, hidden, \"notnull\" FROM pragma_table_xinfo(?) ORDER BY cid",
        [table],
        |row| {
            Ok(Column {
                name: row.get(0)?,
                kind: row.get(1)?,
                key: row.get(2)?,
                computed: row.get::<_, i64>(3)? != 0,
                not_null: row.get(4)?,
            })
        },
    )
}

/// One foreign key of a table that is there.
#[derive(Debug, Clone)]
pub(crate) struct Reference {
    pub(crate) parent: String,
    /// Each column of the child, and the one it names.
    pub(crate) columns: Vec<(String, Option<String>)>,
    /// What an update and a delete of the parent do.
    actions: [String; 2],
}

impl Reference {
    /// The columns of the parent it is to, one for each of its own. One that
    /// names none is to the parent's primary key, which is `primary`.
    pub(crate) fn target(&self, primary: &[String]) -> Vec<String> {
        let named = self.columns.iter().map(|(_, to)| to.clone());
        named
            .collect::<Option<_>>()
            .unwrap_or_else(|| primary.to_owned())
    }
}

pub(crate) fn references(db: &Db, table: &str) -> rusqlite::Result<Vec<Reference>> {
    let rows = db.rows(
        "SELECT id, \"table\", \"from\", \"to\", on_update, on_delete \
         FROM pragma_foreign_key_list(?) ORDER BY id, seq",
        [table],
        |row| {
            let reference = Reference {
                parent: row.get(1)?,
                columns: vec![(row.get(2)?, row.get(3)?)],
                actions: [row.get(4)?, row.get(5)?],
            };
            Ok((row.get::<_, i64>(0)?, reference))
        },
    )?;
    let mut found: BTreeMap<i64, Reference> = BTreeMap::new();
    for (id, row) in rows {
        match found.get_mut(&id) {
            Some(reference) => reference.columns.extend(row.columns),
            None => {
                found.insert(id, row);
            }
        }
    }
    Ok(found.into_values().collect())
}

/// Fails unless every table the migrations made is one its domain declared,
/// and is made as its scope asks.
pub(crate) fn check(db: &Db, domains: &[DomainSpec]) -> Result<(), Problem> {
    let there: BTreeMap<String, (bool, bool)> = db
        .rows(
            "SELECT name, strict, wr FROM pragma_table_list \
             WHERE schema = 'main' AND type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'",
            [],
            |row| Ok((row.get(0)?, (row.get(1)?, row.get(2)?))),
        )
        .map_err(|why| Problem::new("sqlite_schema", why))?
        .into_iter()
        .collect();
    for name in there.keys() {
        if ARCA_TABLES.contains(&name.as_str()) || db.names.index(name).is_some() {
            continue;
        }
        if db.names.table(name).is_none() {
            let of = db.names.domain(name).unwrap_or("sqlite_schema");
            return Err(Problem::new(of, format!("{name} is declared by nobody")));
        }
    }
    for domain in domains {
        for table in domain.tables {
            let problem = |why: String| Problem::new(table.name, why);
            if db.names.domain(table.name) != Some(domain.prefix) {
                return Err(problem(format!("is not {}'s", domain.prefix)));
            }
            let Some((strict, rowless)) = there.get(table.name) else {
                return Err(problem("no migration makes it".to_owned()));
            };
            if !strict {
                return Err(problem("is not STRICT".to_owned()));
            }
            check_table(db, domains, domain, table, *rowless).map_err(problem)?;
        }
        for blob in domain.blobs {
            let columns = declared(domain, blob.table)
                .filter(|table| owner(table.scope).is_some())
                .and_then(|table| columns(db, table.name).ok())
                .unwrap_or_default();
            for column in [blob.digest, blob.holder] {
                let of = columns.iter().find(|it| it.name == column);
                if of.is_none_or(|it| it.kind != "TEXT") {
                    let why = format!("has no text {column} of a tenant's that keeps a blob");
                    return Err(Problem::new(blob.table, why));
                }
            }
        }
        let mut charged = BTreeSet::new();
        for charge in domain.row_bytes {
            let table = charge.table;
            let valid = declared(domain, table).is_some_and(|it| it.scope == TableScope::Athanor);
            if !valid || !charged.insert(table) {
                return Err(Problem::new(
                    table,
                    "row bytes need one NOT NULL INTEGER column of an athanor table",
                ));
            }
        }
        for export in domain.exports {
            let keys = declared(domain, export.table)
                .and_then(|table| keys(db, table.name).ok())
                .unwrap_or_default();
            if !keys.iter().any(|key| same(key, export.key)) {
                let why = format!("has no key ({})", export.key.join(", "));
                return Err(Problem::new(export.table, why));
            }
        }
    }
    Ok(())
}

/// Whether two keys are of the same columns, whichever comes first.
fn same(one: &[String], other: &[impl AsRef<str>]) -> bool {
    let among = |name: &String| other.iter().any(|it| it.as_ref() == name);
    one.len() == other.len() && one.iter().all(among)
}

/// The columns of each key of a table that no two of its rows share, and
/// that holds of all of them: its primary key first.
fn keys(db: &Db, table: &str) -> rusqlite::Result<Vec<Vec<String>>> {
    let mut keys = vec![primary(&columns(db, table)?)];
    let unique = "SELECT name FROM pragma_index_list(?) WHERE \"unique\" AND NOT partial";
    for index in db.rows(unique, [table], |row| row.get::<_, String>(0))? {
        let columns = "SELECT coalesce(name, '') FROM pragma_index_info(?) ORDER BY seqno";
        keys.push(db.rows(columns, [index], |row| row.get(0))?);
    }
    Ok(keys)
}

/// The columns of a table's primary key, in their order.
pub(crate) fn primary(columns: &[Column]) -> Vec<String> {
    let mut key: Vec<_> = columns.iter().filter(|column| column.key > 0).collect();
    key.sort_by_key(|column| column.key);
    key.iter().map(|column| column.name.clone()).collect()
}

fn declared(domain: &DomainSpec, name: &str) -> Option<&'static Table> {
    domain.tables.iter().find(|table| table.name == name)
}

fn check_table(
    db: &Db,
    domains: &[DomainSpec],
    domain: &DomainSpec,
    table: &Table,
    rowless: bool,
) -> Result<(), String> {
    let columns = columns(db, table.name).map_err(|why| why.to_string())?;
    let own = owner(table.scope);
    if let Some(owner) = own {
        let made = "SELECT sql FROM main.sqlite_schema WHERE type = 'table' AND name = ?";
        let made = db.row(made, [table.name], |row| row.get::<_, String>(0));
        let made = made.map_err(|why| why.to_string())?.unwrap_or_default();
        // A key may be of every tenant's rows, and a row that meets another at
        // one would delete it, whoever's it is.
        if sql::replaces(&made)? {
            return Err("a row of it takes the place of another (ON CONFLICT REPLACE)".to_owned());
        }
        if let Some(charge) = domain
            .row_bytes
            .iter()
            .find(|charge| charge.table == table.name)
        {
            for name in [Some(charge.column), charge.yields].into_iter().flatten() {
                let integer = columns.iter().any(|column| {
                    column.name == name && column.kind == "INTEGER" && column.not_null
                });
                if !integer || !sql::nonnegative(&made, name)? {
                    return Err(format!(
                        "row bytes need {name} INTEGER NOT NULL CHECK ({name} >= 0)"
                    ));
                }
            }
        }
        let first = columns.iter().find(|column| column.key == 1);
        if first.is_none_or(|first| first.name != owner) {
            return Err(format!("its primary key does not begin with {owner}"));
        }
        // A key of a STRICT table is never NULL.
        if first.is_none_or(|first| first.kind != "TEXT") {
            return Err(format!("its {owner} is not TEXT"));
        }
    }
    for reference in references(db, table.name).map_err(|why| why.to_string())? {
        let parent = reference.parent.to_ascii_lowercase();
        let of = db.names.domain(&parent);
        // One below it may not be in this home, and then its name alone says
        // whose the table is. One that is here says so itself.
        let below = match of {
            Some(of) => domain.after.contains(&of),
            None => domain.after.iter().any(|it| parent.starts_with(it)),
        };
        if of != Some(domain.prefix) && !below {
            return Err(format!("it refers to {parent}, of no domain below its own"));
        }
        if of.is_some() && db.names.table(&parent).is_none() {
            return Err(format!("it refers to {parent}, which nobody declared"));
        }
        let key = self::columns(db, &parent).map_err(|why| why.to_string())?;
        let to = reference.target(&primary(&key));
        let cascades = |action: &String| !matches!(action.as_str(), "NO ACTION" | "RESTRICT");
        if of != Some(domain.prefix) && reference.actions.iter().any(cascades) {
            return Err(format!(
                "{parent} is another domain's, and its changes cascade"
            ));
        }
        let parents = db.names.table(&parent).and_then(|(_, it)| owner(it.scope));
        if let (Some(own), Some(parents)) = (own, parents) {
            let mut pairs = reference.columns.iter().zip(&to);
            if !pairs.any(|((from, _), to)| from == own && to == parents) {
                return Err(format!("it refers to {parent} without its owner"));
            }
        }
        let lower = |it: &&DomainSpec| Some(it.prefix) == of && it.prefix != domain.prefix;
        if let Some(lower) = domains.iter().find(lower) {
            exported(lower, &parent, &to)?;
        }
    }
    for index in domain.search.iter().filter(|it| it.table == table.name) {
        if own.is_none() {
            return Err(format!("{} is over a table of no tenant", index.name));
        }
        if rowless {
            return Err(format!("{} needs its rowid", index.name));
        }
        let column = columns.iter().find(|column| column.name == index.column);
        if column.is_none_or(|column| column.kind != "TEXT") {
            return Err(format!("{} is over no text of it", index.name));
        }
    }
    Ok(())
}

/// Fails unless `to` is a key of `parent` that `lower` exports.
fn exported(lower: &DomainSpec, parent: &str, to: &[String]) -> Result<(), String> {
    let own = |export: &&crate::Export| export.table == parent && same(to, export.key);
    match lower.exports.iter().find(own) {
        Some(_) => Ok(()),
        None => Err(format!(
            "it refers to {parent} ({}), a key {} does not export",
            to.join(", "),
            lower.prefix
        )),
    }
}

/// What a full-text index is made of: the index, and what keeps it as its
/// table is, in the transaction that changes the table. It holds words and
/// the rowids they are at, and no text of its own.
///
/// A rowid is a place in the file. Nothing gives it out, and nothing may
/// `VACUUM` the file without making its indexes again.
fn index_parts(index: &SearchIndex) -> Vec<(String, String)> {
    let part = |rest: &str| format!("{}{rest}", index.name);
    let (name, table, column) = (
        sql::name(index.name),
        sql::name(index.table),
        sql::name(index.column),
    );
    let forget = format!(
        "INSERT INTO {name} ({name}, rowid, {column}) VALUES ('delete', old.rowid, old.{column});"
    );
    let learn = format!("INSERT INTO {name} (rowid, {column}) VALUES (new.rowid, new.{column});");
    let trigger = |rest: &str, when: String, does: String| {
        let made = part(rest);
        let sql = format!(
            "CREATE TRIGGER {} AFTER {when} ON {table} BEGIN {does} END",
            sql::name(&made)
        );
        (made, sql)
    };
    vec![
        (
            part(""),
            format!(
                "CREATE VIRTUAL TABLE {name} USING fts5({column}, content={})",
                sql::text(index.table)
            ),
        ),
        trigger(TRIGGERS[0], "INSERT".into(), learn.clone()),
        trigger(TRIGGERS[1], "DELETE".into(), forget.clone()),
        trigger(
            TRIGGERS[2],
            format!("UPDATE OF {column}"),
            format!("{forget} {learn}"),
        ),
    ]
}

/// Every full-text index the file has, declared or not.
fn indexes(db: &Db) -> rusqlite::Result<Vec<String>> {
    let virtuals = "SELECT name FROM pragma_table_list WHERE schema = 'main' AND type = 'virtual'";
    db.rows(virtuals, [], |row| row.get(0))
}

/// By which it is looked for whether a row refers to a blob as its holder's.
/// It is asked of every declared column before one is let go of.
const HELD: &str = "arca_held_";

fn held_index(table: &str, column: &str) -> String {
    format!("{HELD}{table}_{column}")
}

/// Every such index the file has, and the table it is on.
fn held_indexes(db: &Db) -> rusqlite::Result<Vec<(String, String)>> {
    let own = "SELECT name, tbl_name FROM main.sqlite_schema \
               WHERE type = 'index' AND name LIKE 'arca\\_held\\_%' ESCAPE '\\'";
    db.rows(own, [], |row| Ok((row.get(0)?, row.get(1)?)))
}

/// Drops the indexes of each domain that is `changing`, before its tables
/// do. They hold nothing the tables do not.
pub(crate) fn unindex(db: &Db, changing: impl Fn(&str) -> bool) -> rusqlite::Result<()> {
    for (name, table) in held_indexes(db)? {
        if db.names.domain(&table).is_some_and(&changing) {
            db.batch(&format!("DROP INDEX {}", sql::name(&name)))?;
        }
    }
    for name in indexes(db)? {
        if db.names.domain(&name).is_some_and(&changing) {
            drop_index(db, &name)?;
        }
    }
    Ok(())
}

/// Makes every index that is not there as it is declared, from the rows its
/// table has, and drops one that no domain declares any more.
pub(crate) fn index(db: &Db, domains: &[DomainSpec]) -> Result<(), Problem> {
    let there = indexes(db).map_err(|why| Problem::new("sqlite_schema", why))?;
    for name in there.iter().filter(|name| db.names.index(name).is_none()) {
        drop_index(db, name).map_err(|why| Problem::new("sqlite_schema", why))?;
    }
    let blobs = domains.iter().flat_map(|domain| {
        let owner_of = |name: &str| declared(domain, name).and_then(|table| owner(table.scope));
        let blobs = domain.blobs.iter();
        blobs.filter_map(move |blob| Some((blob, owner_of(blob.table)?)))
    });
    let blobs: Vec<_> = blobs.collect();
    for (name, table) in held_indexes(db).map_err(|why| Problem::new("sqlite_schema", why))? {
        let wanted = |(blob, _): &(&BlobColumn, &str)| {
            blob.table == table && held_index(blob.table, blob.digest) == name
        };
        if !blobs.iter().any(wanted) {
            let dropped = db.batch(&format!("DROP INDEX {}", sql::name(&name)));
            dropped.map_err(|why| Problem::new("sqlite_schema", why))?;
        }
    }
    for (blob, owner) in blobs {
        let index = sql::name(&held_index(blob.table, blob.digest));
        let [on, owner, digest, holder] =
            [blob.table, owner, blob.digest, blob.holder].map(sql::name);
        db.batch(&format!(
            "CREATE INDEX IF NOT EXISTS {index} ON {on} ({owner}, {digest}, {holder}) \
             WHERE {digest} IS NOT NULL"
        ))
        .map_err(|why| Problem::new(blob.table, why))?;
    }
    for domain in domains {
        for index in domain.search {
            let problem = |why: &str| Problem::new(index.name, why);
            if db.names.domain(index.name) != Some(domain.prefix) {
                return Err(problem("is not its domain's"));
            }
            if declared(domain, index.table).is_none() {
                return Err(problem("is over no table of its domain"));
            }
            make(db, index).map_err(|why| problem(&why.to_string()))?;
        }
    }
    Ok(())
}

/// What an index's triggers are called, after its name.
const TRIGGERS: [&str; 3] = ["_inserted", "_deleted", "_updated"];

fn drop_index(db: &Db, name: &str) -> rusqlite::Result<()> {
    for rest in TRIGGERS {
        let trigger = sql::name(&format!("{name}{rest}"));
        db.batch(&format!("DROP TRIGGER IF EXISTS {trigger}"))?;
    }
    db.batch(&format!("DROP TABLE IF EXISTS {}", sql::name(name)))
}

fn make(db: &Db, index: &SearchIndex) -> rusqlite::Result<()> {
    let parts = index_parts(index);
    let there = |name: &str| {
        let sql = "SELECT sql FROM sqlite_schema WHERE name = ?";
        db.row(sql, [name], |row| row.get::<_, String>(0))
    };
    let mut same = true;
    for (name, made) in &parts {
        same &= there(name)?.as_ref() == Some(made);
    }
    if same {
        return Ok(());
    }
    drop_index(db, index.name)?;
    for (_, made) in &parts {
        db.batch(made)?;
    }
    let name = sql::name(index.name);
    // A word nobody's row holds any more is not left in the file either.
    db.batch(&format!(
        "INSERT INTO {name} ({name}, rank) VALUES ('secure-delete', 1);
         INSERT INTO {name} ({name}) VALUES ('rebuild')"
    ))
}

/// Gives `db` the view of every tenant's table that shows one scope's rows.
/// They are the connection's own, and the file holds none.
pub(crate) fn views(db: &Db, domains: &[DomainSpec]) -> rusqlite::Result<()> {
    let tables = domains.iter().flat_map(|domain| domain.tables);
    let views = tables.filter_map(|table| {
        let owner = sql::name(owner(table.scope)?);
        let view = sql::name(&format!("{OWN}{}", table.name));
        let table = sql::name(table.name);
        Some(format!(
            "CREATE TEMP VIEW {view} AS SELECT * FROM main.{table} WHERE {owner} = {SCOPE}();\n"
        ))
    });
    db.batch(&views.collect::<String>())
}

/// Fails unless Arca's own tables are whole.
pub(crate) fn whole(db: &Db) -> rusqlite::Result<Result<(), &'static str>> {
    for table in ARCA_TABLES {
        let sql = format!("PRAGMA main.quick_check({})", sql::name(table));
        if db.row(&sql, [], |row| row.get::<_, String>(0))?.as_deref() != Some("ok") {
            return Ok(Err(table));
        }
    }
    Ok(Ok(()))
}
