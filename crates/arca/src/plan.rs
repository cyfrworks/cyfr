// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every statement a home will run, made and judged once as it opens. A
//! statement that is not here is not run.

use std::collections::{HashMap, HashSet};

use rusqlite::Statement as Prepared;

use crate::db::Db;
use crate::domain::{DomainSpec, SearchIndex, Shape, Statement, Table};
use crate::event::ConsumerSpec;
use crate::guard::{Mode, OWN, Reach, SCOPE, owner};
use crate::holding::{Referring, Refers};
use crate::schema::{self, Problem, Reference};
use crate::sql::{self, Text};

/// One statement, as SQLite runs it.
#[derive(Debug)]
pub(crate) struct Plan {
    pub(crate) statement: Statement,
    pub(crate) sql: String,
    pub(crate) mode: Mode,
    pub(crate) reach: Reach,
    /// Its parameters by their places, without the colon.
    pub(crate) params: Vec<String>,
    /// What it answers with, by their places.
    pub(crate) columns: Vec<String>,
}

/// The statements by which Arca runs one consumer.
#[derive(Debug)]
pub(crate) struct Owed {
    pub(crate) spec: ConsumerSpec,
    /// The first record of its kinds after its cursor.
    pub(crate) next: String,
    /// The first that it is to be handed again.
    pub(crate) again: String,
    /// Whether there is one of either.
    pub(crate) behind: String,
    /// Moves its cursor to `?2`, and never back.
    pub(crate) pass: String,
    /// Keeps the record `?2` for a person.
    pub(crate) park: String,
    /// The last record it passed, or 0.
    pub(crate) place: String,
    /// Whether it gave up on the record `?2`.
    pub(crate) gave_up: String,
    /// The last record of `?2`, of its kinds, and whether it is through with that.
    pub(crate) last: String,
}

impl Owed {
    fn hears(&self, kind: &str) -> bool {
        self.spec.subscribes.iter().any(|it| it.name() == kind)
    }
}

/// Deletes some of what a scope left in one table.
#[derive(Debug)]
pub(crate) struct Purge {
    pub(crate) table: Table,
    /// At most `?1` rows, of those no row of the table itself refers to.
    pub(crate) sql: String,
    /// Whether the scope has any there.
    pub(crate) left: String,
}

/// Where a domain's consumers keep the records they gave up on, those of an
/// earlier release's among them.
#[derive(Debug)]
pub(crate) struct Kept {
    pub(crate) table: &'static str,
    /// Every record in it, by who gave up on it, and why each did.
    pub(crate) sql: String,
    /// Takes the record `?2` that `?1` gave up on out of it.
    pub(crate) drop: String,
    /// Takes every record of the scope `?1` out of it.
    pub(crate) forget: String,
}

/// Deletes the records that nobody is owed any more.
#[derive(Debug, Default)]
pub(crate) struct Prune {
    /// Every kind there is a record of, whoever hears it.
    pub(crate) kinds: String,
    /// Up to `?4` of the kind `?1`, no later than the record `?2` and no
    /// younger than `?3`, the oldest first. One that a consumer gave up on
    /// stays until somebody has seen to it.
    pub(crate) sql: String,
    /// Up to `?2` lines of what became of such records, no younger than `?1`,
    /// the oldest first: not of one that is still there to be seen to.
    pub(crate) log: String,
}

#[derive(Debug, Default)]
pub(crate) struct Plans {
    statements: HashMap<(&'static str, &'static str), Plan>,
    owed: Vec<Owed>,
    /// Each domain's that has one.
    pub(crate) kept: Vec<Kept>,
    pub(crate) prune: Prune,
    /// Each domain's tables, a table before those it refers to.
    purges: HashMap<&'static str, Vec<Purge>>,
    /// The kinds of record this home's domains said they emit.
    pub(crate) emits: Vec<&'static str>,
    pub(crate) blobs: Referring,
}

impl Plans {
    /// `domains`' statements, against the tables `db` has.
    pub(crate) fn compile(db: &Db, domains: &[DomainSpec]) -> Result<Self, Problem> {
        let mut plans = Self::default();
        let real = Real::of(db).map_err(|why| Problem::new("sqlite_schema", why))?;
        for domain in domains {
            for statement in domain.statements {
                let plan = plan(db, &real, domain, statement)
                    .map_err(|why| Problem::new(statement.name, why))?;
                let same = (domain.prefix, statement.name);
                if plans.statements.insert(same, plan).is_some() {
                    return Err(Problem::new(statement.name, "is declared twice"));
                }
            }
            for spec in domain.consumers {
                let owed = owed(db, domain, spec).map_err(|why| Problem::new(spec.name, why))?;
                plans.owed.push(owed);
            }
            plans.kept.extend(kept(db, domain)?);
            plans.purges.insert(domain.prefix, purges(db, domain)?);
            let kinds = domain.emits.iter().map(|kind| kind.name());
            plans.emits.extend(kinds);
        }
        plans.prune = prune(db, &plans.kept).map_err(|why| Problem::new("outbox", why))?;
        plans.blobs = referring(domains);
        for sql in plans.blobs.all() {
            db.judge(Mode::Own, sql, |_| ())
                .map_err(|why| Problem::new("blobs", why))?;
        }
        Ok(plans)
    }

    /// The plan of `statement`, if it is one `domain` declared.
    pub(crate) fn of(&self, domain: &'static str, statement: &Statement) -> Option<&Plan> {
        let plan = self.statements.get(&(domain, statement.name));
        plan.filter(|plan| plan.statement == *statement)
    }

    #[cfg(feature = "testkit")]
    pub(crate) fn of_domain(&self, domain: &'static str) -> impl Iterator<Item = &Plan> {
        let own = self.statements.iter();
        own.filter(move |((of, _), _)| *of == domain)
            .map(|(_, plan)| plan)
    }

    pub(crate) fn consumer(&self, spec: &ConsumerSpec) -> Option<&Owed> {
        self.owed.iter().find(|owed| owed.spec == *spec)
    }

    /// Every consumer there is.
    pub(crate) fn consumers(&self) -> impl Iterator<Item = &Owed> {
        self.owed.iter()
    }

    /// The consumers of `kind`.
    pub(crate) fn hearing(&self, kind: &str) -> impl Iterator<Item = &Owed> {
        self.owed.iter().filter(move |owed| owed.hears(kind))
    }

    /// Whether something is being erased by a record of `kind`.
    pub(crate) fn erases(&self, kind: &str) -> bool {
        let mut kinds = self.owed.iter().flat_map(|owed| owed.spec.subscribes);
        kinds.any(|it| it.name() == kind && it.erases())
    }

    /// The consumers of `kind` but `spec`.
    pub(crate) fn beside(&self, spec: &ConsumerSpec, kind: &str) -> impl Iterator<Item = &Owed> {
        self.hearing(kind)
            .filter(|owed| owed.spec.name != spec.name)
    }

    pub(crate) fn purge(&self, domain: &'static str) -> Option<&[Purge]> {
        self.purges.get(domain).map(Vec::as_slice)
    }
}

/// What asks every column that keeps a blob, of every domain.
fn referring(domains: &[DomainSpec]) -> Referring {
    let declared = domains.iter().flat_map(|domain| {
        let columns = domain.blobs.iter();
        columns.filter_map(|it| {
            let table = domain.tables.iter().find(|table| table.name == it.table)?;
            Some(Refers {
                table: sql::name(it.table),
                owner: sql::name(owner(table.scope)?),
                digest: sql::name(it.digest),
                holder: sql::name(it.holder),
            })
        })
    });
    Referring::by(&declared.collect::<Vec<_>>())
}

/// What a prepared statement takes, and what it answers with.
type Faces = (Vec<String>, Vec<String>);

fn faces(prepared: &Prepared<'_>) -> Result<Faces, String> {
    let params = (1..=prepared.parameter_count()).map(|at| {
        let name = prepared.parameter_name(at)?.strip_prefix(':')?;
        Some(name.to_owned())
    });
    let params = params
        .collect::<Option<_>>()
        .ok_or("a parameter is written `:name`")?;
    let columns = prepared.column_names().map(str::to_owned);
    Ok((params, columns.collect()))
}

/// Everything in a file that has a name, Arca's and SQLite's included.
struct Real(HashSet<String>);

impl Real {
    fn of(db: &Db) -> rusqlite::Result<Self> {
        let names = db.rows(
            "SELECT lower(name) FROM main.sqlite_schema UNION \
             SELECT lower(name) FROM temp.sqlite_schema UNION \
             SELECT lower(name) FROM pragma_module_list",
            [],
            |row| row.get(0),
        )?;
        Ok(Self(names.into_iter().collect()))
    }

    fn has(&self, name: &str) -> bool {
        let kept = [OWN, "sqlite_", "pragma_"];
        self.0.contains(name) || kept.iter().any(|kept| name.starts_with(kept))
    }
}

/// Holds text a domain wrote to what it may name, and says what kinds of
/// table that is. SQLite is asked nothing here: it does not tell of every
/// table it reads (`Names::reads`), and one cannot be read unnamed.
fn named(db: &Db, real: &Real, domain: &DomainSpec, text: &Text<'_>) -> Result<Reach, String> {
    if let Some(name) = text.withs().iter().find(|name| real.has(name)) {
        return Err(format!("its WITH takes the name {name}"));
    }
    let mut reach = Reach::default();
    for name in text.names().filter(|name| real.has(name)) {
        let scope = db.names.shown(domain.prefix, &name);
        reach.add(scope.ok_or_else(|| format!("it names {name}, which it may not read"))?);
        if db.names.is_lent(domain.prefix, &name) && text.joins_unsaid() {
            // SQLite does not tell of the columns such a join matches, and one
            // of them may be what the other domain keeps to itself.
            return Err(format!("it joins {name} by columns it does not say"));
        }
    }
    Ok(reach)
}

/// Prepares a query of a domain's words under the rules that are for them,
/// which it is run under too.
fn judge(db: &Db, domain: &DomainSpec, text: &Text<'_>) -> Result<(Faces, Mode), String> {
    let mode = Mode::Declared {
        domain: domain.prefix,
        withs: text.withs().into(),
    };
    let look = |prepared: &Prepared<'_>| {
        if prepared.column_count() == 0 || !prepared.readonly() || prepared.is_explain() != 0 {
            return Err("it is not a query".to_owned());
        }
        faces(prepared)
    };
    let faces = db.judge(mode.clone(), text.source(), look);
    Ok((faces.map_err(|why| why.to_string())??, mode))
}

fn plan(db: &Db, real: &Real, domain: &DomainSpec, statement: &Statement) -> Result<Plan, String> {
    let made = |sql: String, mode: Mode, reach| {
        let faces = db.judge(mode.clone(), &sql, faces);
        let (params, columns) = faces.map_err(|why| why.to_string())??;
        Ok(Plan {
            statement: *statement,
            sql,
            mode,
            reach,
            params,
            columns,
        })
    };
    let own = |name: &str| {
        let table = domain.tables.iter().find(|table| table.name == name);
        table.ok_or_else(|| format!("{name} is no table of its domain"))
    };
    let change = Mode::Change(domain.prefix);
    match statement.shape {
        Shape::Query { sql } => {
            let text = Text::read(sql)?;
            let reach = named(db, real, domain, &text)?;
            let ((params, columns), mode) = judge(db, domain, &text)?;
            Ok(Plan {
                statement: *statement,
                sql: sql.to_owned(),
                mode,
                reach,
                params,
                columns,
            })
        }
        Shape::Search {
            index,
            words,
            from,
            condition,
            limit,
        } => {
            let index = domain.search.iter().find(|it| it.name == index);
            let index = index.ok_or("it searches no index of its domain")?;
            let table = own(index.table)?;
            let row = looks_in(table, from)?;
            let reach = pieces(db, real, domain, (table, &row), &[], condition)?;
            made(
                search(db, index, (table, &row), words, condition, limit)?,
                Mode::Search(index),
                reach,
            )
        }
        Shape::Insert { table, columns } => {
            let table = own(table)?;
            if columns.iter().any(|column| owns(table, column)) {
                return Err("it names its owner's column, which Arca writes".to_owned());
            }
            let scope = owner(table.scope);
            let scope = scope.map(|owner| (sql::name(owner), format!("{SCOPE}()")));
            let given = columns
                .iter()
                .map(|column| (sql::name(column), format!(":{column}")));
            let (names, values): (Vec<_>, Vec<_>) = scope.into_iter().chain(given).unzip();
            let sql = format!(
                "INSERT INTO main.{} ({}) VALUES ({})",
                sql::name(table.name),
                names.join(", "),
                values.join(", ")
            );
            made(sql, change, Reach::of(table.scope))
        }
        Shape::Update {
            table,
            set,
            condition,
        } => {
            let table = own(table)?;
            let set = Text::read(set)?.assignments()?;
            if set.iter().any(|(column, _)| owns(table, column)) {
                return Err("it sets its owner's column".to_owned());
            }
            let values = set.iter().map(|(_, value)| *value).collect::<Vec<_>>();
            let reach = pieces(db, real, domain, (table, table.name), &values, condition)?;
            let set = set
                .iter()
                .map(|(column, value)| format!("{} = ({value})", sql::name(column)));
            let sql = format!(
                "UPDATE main.{} SET {} WHERE {}",
                sql::name(table.name),
                set.collect::<Vec<_>>().join(", "),
                held(table, condition)
            );
            made(sql, change, reach)
        }
        Shape::Delete { table, condition } => {
            let table = own(table)?;
            let reach = pieces(db, real, domain, (table, table.name), &[], condition)?;
            let sql = format!(
                "DELETE FROM main.{} WHERE {}",
                sql::name(table.name),
                held(table, condition)
            );
            made(sql, change, reach)
        }
    }
}

/// Whether `column` is the one that says whose a row of `table` is, in any
/// case: SQLite's names have none.
fn owns(table: &Table, column: &str) -> bool {
    owner(table.scope).is_some_and(|owner| column.eq_ignore_ascii_case(owner))
}

/// `condition`, of this scope's rows alone.
fn held(table: &Table, condition: &str) -> String {
    match owner(table.scope) {
        Some(owner) => format!("{} = {SCOPE}() AND ({condition})", sql::name(owner)),
        None => format!("({condition})"),
    }
}

/// Judges each piece a domain wrote of a change or a search as what it is in
/// it: a value computed from a row of the table, which it calls `row`, or a
/// condition on one. Each is whole by itself, so none reaches past the
/// parentheses Arca puts it in.
fn pieces(
    db: &Db,
    real: &Real,
    domain: &DomainSpec,
    (table, row): (&Table, &str),
    values: &[&str],
    condition: &str,
) -> Result<Reach, String> {
    let mut reach = Reach::of(table.scope);
    for piece in values.iter().chain([&condition]) {
        reach = reach.and(named(db, real, domain, &Text::read(piece)?)?);
    }
    let values = values.iter().map(|value| format!("({value})"));
    let values: Vec<_> = values.chain(["1".to_owned()]).collect();
    let rows = match owner(table.scope) {
        Some(_) => sql::name(&format!("{OWN}{}", table.name)),
        None => sql::name(table.name),
    };
    let text = format!(
        "SELECT {} FROM {rows} AS {} WHERE ({condition})",
        values.join(", "),
        sql::name(row)
    );
    judge(db, domain, &Text::read(&text)?)?;
    Ok(reach)
}

/// What a search calls a row of `table`, by its `from`.
fn looks_in(table: &Table, from: &str) -> Result<String, String> {
    let from = Text::read(from)?;
    let rows = from
        .table()
        .filter(|(rows, _)| rows.strip_prefix(OWN) == Some(table.name));
    let (_, row) = rows.ok_or_else(|| format!("it looks in other than {OWN}{}", table.name))?;
    Ok(row.to_owned())
}

/// The rows of one scope an index finds and `condition` holds of, best first.
/// What orders them is computed from every tenant's rows, so it is not among
/// the columns.
fn search(
    db: &Db,
    index: &SearchIndex,
    (table, row): (&Table, &str),
    words: &str,
    condition: &str,
    limit: u32,
) -> Result<String, String> {
    let words = Text::read(words)?;
    let words = words.param().ok_or("its words are not one parameter")?;
    let owner = owner(table.scope).ok_or("its table is no tenant's")?;
    let row = sql::name(row);
    let columns = schema::columns(db, table.name).map_err(|why| why.to_string())?;
    let columns = columns
        .iter()
        .map(|column| format!("{row}.{}", sql::name(&column.name)));
    let name = sql::name(index.name);
    Ok(format!(
        "SELECT {} FROM main.{name} AS arca_found JOIN main.{} AS {row} \
         ON {row}.rowid = arca_found.rowid \
         WHERE arca_found.{name} MATCH :{words} AND {row}.{} = {SCOPE}() AND ({condition}) \
         ORDER BY arca_found.rank, arca_found.rowid LIMIT {limit}",
        columns.collect::<Vec<_>>().join(", "),
        sql::name(table.name),
        sql::name(owner),
    ))
}

/// The table that `domain`'s consumers keep what they gave up on in. It has
/// one name in every release, by which it is found once they are gone.
fn parked(domain: &DomainSpec) -> String {
    format!("{}parked", domain.prefix)
}

/// What reads that table, if `domain` has it.
fn kept(db: &Db, domain: &DomainSpec) -> Result<Option<Kept>, Problem> {
    let name = parked(domain);
    let Some(table) = domain.tables.iter().find(|table| table.name == name) else {
        return Ok(None);
    };
    let sql = format!(
        "SELECT given.consumer, given.seq, had.scope_id, had.kind, given.at, \
         (SELECT log.reason FROM main.outbox_log AS log WHERE log.consumer = given.consumer \
         AND log.seq = given.seq AND log.what = 'parked' ORDER BY log.id DESC LIMIT 1) \
         FROM main.{} AS given JOIN main.outbox AS had ON had.seq = given.seq \
         ORDER BY given.consumer, given.seq",
        sql::name(table.name)
    );
    let drop = format!(
        "DELETE FROM main.{} WHERE consumer = ?1 AND seq = ?2",
        sql::name(table.name)
    );
    let forget = format!(
        "DELETE FROM main.{} WHERE seq IN (SELECT given.seq FROM main.{} AS given \
         JOIN main.outbox AS had ON had.seq = given.seq WHERE had.scope_id = ?1)",
        sql::name(table.name),
        sql::name(table.name)
    );
    for sql in [&sql, &drop, &forget] {
        db.judge(Mode::Own, sql, |_| ())
            .map_err(|why| Problem::new(table.name, why))?;
    }
    let table = table.name;
    Ok(Some(Kept {
        table,
        sql,
        drop,
        forget,
    }))
}

/// What runs a consumer, once its two tables are found to be as Arca
/// writes them.
fn owed(db: &Db, domain: &DomainSpec, spec: &ConsumerSpec) -> Result<Owed, String> {
    for name in [spec.cursors, spec.parked] {
        let own = domain.tables.iter().find(|table| table.name == name);
        if own.is_none_or(|table| table.scope != crate::TableScope::Home) {
            return Err(format!("{name} is no table of its domain's, of the home"));
        }
    }
    let kept = parked(domain);
    if spec.parked != kept {
        return Err(format!("what it gives up on is not kept in {kept}"));
    }
    let (cursors, parked) = (sql::name(spec.cursors), sql::name(spec.parked));
    let kinds = spec.subscribes.iter().map(|kind| sql::text(kind.name()));
    let kinds = kinds.collect::<Vec<_>>().join(", ");
    if kinds.is_empty() {
        return Err("it hears nothing".to_owned());
    }
    let cursor = format!("coalesce((SELECT seq FROM main.{cursors} WHERE consumer = ?1), 0)");
    let again = format!(
        "FROM main.outbox_again AS again JOIN main.outbox AS had ON had.seq = again.seq \
         WHERE again.consumer = ?1 AND had.kind IN ({kinds})"
    );
    let owed = Owed {
        spec: *spec,
        next: format!(
            "SELECT seq, scope_id, kind, source_id, source_revision, payload, at \
             FROM main.outbox WHERE kind IN ({kinds}) AND seq > {cursor} ORDER BY seq LIMIT 1"
        ),
        behind: format!(
            "SELECT EXISTS (SELECT 1 FROM main.outbox WHERE kind IN ({kinds}) AND seq > {cursor}) \
             OR EXISTS (SELECT 1 {again})"
        ),
        again: format!(
            "SELECT had.seq, had.scope_id, had.kind, had.source_id, had.source_revision, \
             had.payload, had.at {again} ORDER BY again.seq LIMIT 1"
        ),
        pass: format!(
            "INSERT INTO main.{cursors} (consumer, seq) VALUES (?1, ?2) \
             ON CONFLICT (consumer) DO UPDATE SET seq = max(seq, excluded.seq)"
        ),
        park: format!("INSERT INTO main.{parked} (consumer, seq, at) VALUES (?1, ?2, ?3)"),
        place: format!("SELECT {cursor}"),
        gave_up: format!(
            "SELECT EXISTS (SELECT 1 FROM main.{parked} WHERE consumer = ?1 AND seq = ?2)"
        ),
        last: format!(
            "SELECT seq, source_revision, at, seq <= {cursor} \
             AND NOT EXISTS (SELECT 1 FROM main.{parked} AS given \
             WHERE given.consumer = ?1 AND given.seq = outbox.seq) \
             AND NOT EXISTS (SELECT 1 FROM main.outbox_again AS again \
             WHERE again.consumer = ?1 AND again.seq = outbox.seq) \
             FROM main.outbox WHERE kind IN ({kinds}) AND source_id = ?2 ORDER BY seq DESC LIMIT 1"
        ),
    };
    let Owed {
        next,
        again,
        behind,
        pass,
        park,
        place,
        gave_up,
        last,
        ..
    } = &owed;
    for sql in [next, again, behind, pass, park, place, gave_up, last] {
        db.judge(Mode::Own, sql, |_| ())
            .map_err(|why| why.to_string())?;
    }
    Ok(owed)
}

/// What deletes the records that are owed to nobody and in no table of
/// `kept`, and what is written down of those.
fn prune(db: &Db, kept: &[Kept]) -> Result<Prune, String> {
    let kept = kept.iter().map(|kept| sql::name(kept.table));
    let kept = kept.chain(std::iter::once("outbox_again".to_owned()));
    let kept = kept.map(|table| format!(" AND seq NOT IN (SELECT seq FROM main.{table})"));
    let kept = kept.collect::<String>();
    let prune = Prune {
        kinds: "WITH RECURSIVE kinds (kind) AS (SELECT min(kind) FROM main.outbox UNION ALL \
                SELECT (SELECT min(kind) FROM main.outbox WHERE kind > kinds.kind) FROM kinds \
                WHERE kinds.kind IS NOT NULL) SELECT kind FROM kinds WHERE kind IS NOT NULL"
            .to_owned(),
        sql: format!(
            "DELETE FROM main.outbox WHERE seq IN (SELECT seq \
             FROM main.outbox INDEXED BY outbox_age \
             WHERE kind = ?1 AND at <= ?3 AND seq <= ?2{kept} ORDER BY at, seq LIMIT ?4)"
        ),
        log: format!(
            "DELETE FROM main.outbox_log WHERE id IN (SELECT id FROM main.outbox_log \
             INDEXED BY outbox_log_age WHERE at <= ?1{kept} ORDER BY at, id LIMIT ?2)"
        ),
    };
    for sql in [&prune.kinds, &prune.sql, &prune.log] {
        db.judge(Mode::Own, sql, |_| ())
            .map_err(|why| why.to_string())?;
    }
    Ok(prune)
}

/// How to delete a scope's rows of every tenant's table of `domain`, a row
/// before those it refers to.
fn purges(db: &Db, domain: &DomainSpec) -> Result<Vec<Purge>, Problem> {
    let mut left = Vec::new();
    for table in domain.tables {
        if let Some(owner) = owner(table.scope) {
            let found = schema::references(db, table.name)
                .and_then(|references| Ok((references, schema::columns(db, table.name)?)));
            let (references, columns) = found.map_err(|why| Problem::new(table.name, why))?;
            let key = schema::primary(&columns);
            left.push((table, owner, key, references));
        }
    }
    let mut purges = Vec::new();
    while !left.is_empty() {
        // One that no other table left refers to.
        let free = left.iter().position(|(table, ..)| {
            left.iter().all(|(other, .., references)| {
                other.name == table.name
                    || references
                        .iter()
                        .all(|it| !it.parent.eq_ignore_ascii_case(table.name))
            })
        });
        let Some(free) = free else {
            let why = "it and others of its domain refer to each other in a ring";
            return Err(Problem::new(left[0].0.name, why));
        };
        let (table, owner, key, references) = left.remove(free);
        let purge = Purge {
            table: *table,
            sql: purge(table, owner, &key, &references),
            left: format!(
                "SELECT EXISTS (SELECT 1 FROM main.{} WHERE {} = {SCOPE}())",
                sql::name(table.name),
                sql::name(owner)
            ),
        };
        for sql in [&purge.sql, &purge.left] {
            db.judge(Mode::Change(domain.prefix), sql, |_| ())
                .map_err(|why| Problem::new(table.name, why))?;
        }
        purges.push(purge);
    }
    Ok(purges)
}

fn purge(table: &Table, owner: &str, key: &[String], references: &[Reference]) -> String {
    let columns = |of: &str| {
        let columns = key
            .iter()
            .map(|column| format!("{of}{}", sql::name(column)));
        columns.collect::<Vec<_>>().join(", ")
    };
    // A row of the same table that refers to this one goes first.
    let within = references
        .iter()
        .filter(|it| it.parent.eq_ignore_ascii_case(table.name));
    let last = within.map(|reference| {
        // One that names no column is to the primary key, each to its own.
        let pairs = reference.columns.iter().zip(reference.target(key));
        let pairs = pairs
            .map(|((from, _), to)| format!("child.{} = gone.{}", sql::name(from), sql::name(&to)));
        format!(
            " AND NOT EXISTS (SELECT 1 FROM main.{} AS child WHERE {} AND ({}) <> ({}))",
            sql::name(table.name),
            pairs.collect::<Vec<_>>().join(" AND "),
            columns("child."),
            columns("gone."),
        )
    });
    let some = format!(
        "SELECT {} FROM main.{table} AS gone WHERE gone.{} = {SCOPE}(){} LIMIT ?1",
        columns("gone."),
        sql::name(owner),
        last.collect::<String>(),
        table = sql::name(table.name),
    );
    format!(
        "DELETE FROM main.{} WHERE {}",
        sql::name(table.name),
        sql::among(&columns(""), &some)
    )
}

#[cfg(test)]
mod tests;
