// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Trying what a domain declared, on rows that are the same in every scope
//! but for whose they are: a statement that shows, counts or changes one of
//! another scope comes to something else once that scope is there. Two that
//! fail alike come to the same too, so each must also once do what it says.

use std::collections::{BTreeMap, HashMap};
use std::time::Duration;

use prima::{AthanorId, PersonId, ScopeId, SharedThreadId};

use super::{clock, terms, told};
use crate::domain::{DomainSpec, Shape, Statement, Table};
use crate::engine::{Engine, Place};
use crate::error::StoreError;
use crate::guard::{Reach, owner};
use crate::open::{self, Terms};
use crate::plan::Plan;
use crate::schema::{self, Column};
use crate::sql;
use crate::tx::{Params, Purged, Value};

/// What a statement is given, one after the other. The rows hold 1 and 2.
const TRIES: [Give; 6] = [
    // As its columns hold them: a row that is there, and one that is not.
    Give::Fitting(1),
    Give::Fitting(3),
    Give::Same(Value::Integer(0)),
    Give::Same(Value::Integer(1)),
    Give::Same(Value::Text("1")),
    Give::Same(Value::Null),
];

#[derive(Clone, Copy)]
enum Give {
    /// This number, in the kind of the column each parameter is named for.
    Fitting(u8),
    /// This for each of them.
    Same(Value<'static>),
}

/// Runs every statement of `spec` as `testkit::check` says, in homes that have
/// the domains `below` too, and on which `after` was run once they were open.
pub(super) fn compare(below: &[DomainSpec], spec: DomainSpec, after: &str) -> Result<(), String> {
    let [mine, other] = [1, 2].map(|it| ScopeId::Athanor(AthanorId::mint(1, [it; 10])));
    let [thread, beside] = [3, 4].map(|it| ScopeId::Shared(SharedThreadId::mint(1, [it; 10])));
    let person = PersonId::mint(1, [5; 10]);
    // Each statement of the domain, once it was run anywhere, and why it
    // failed if it always did.
    let mut ran: BTreeMap<&str, Option<StoreError>> = BTreeMap::new();
    for (place, scopes) in [
        (Place::Athanor(mine), [mine, other, thread, beside]),
        (Place::Shared(thread, person), [thread, beside, mine, other]),
        (Place::Security, [mine, other, thread, beside]),
    ] {
        let alone = Bench::of(below, spec, &scopes[..1])?;
        let crowded = Bench::of(below, spec, &scopes)?;
        for bench in [&alone, &crowded] {
            bench.engine.db.batch(after).expect("a test's own SQL");
        }
        let others = crowded.others();
        let plans = alone.engine.plans.of_domain(spec.prefix);
        for plan in plans.filter(|plan| place.admits(plan.reach)) {
            let name = plan.statement.name;
            for give in TRIES {
                let one = alone.run(plan, place, give);
                let all = crowded.run(plan, place, give);
                let how = if one.answer == Err(StoreError::Timeout) {
                    "does not end"
                } else if one.answer != all.answer {
                    "shows another scope's rows"
                } else if one.own != all.own {
                    "goes by another scope's rows"
                } else if all.others != others {
                    "changes another scope's rows"
                } else {
                    let failed = one.answer.err();
                    let so_far = ran.entry(name).or_insert_with(|| failed.clone());
                    if failed.is_none() {
                        *so_far = None;
                    }
                    continue;
                };
                return Err(format!("{name} {how}"));
            }
        }
        if place != Place::Security {
            crowded.purges()?;
        }
    }
    for Statement { name, .. } in spec.statements {
        match ran.get(name) {
            Some(None) => {}
            Some(Some(why)) => return Err(format!("{name} is never done: {why}")),
            None => {
                return Err(format!(
                    "{name} runs nowhere: no transaction has all its tables"
                ));
            }
        }
    }
    Ok(())
}

/// A home of one domain, filled, for trying its statements in.
struct Bench {
    engine: Engine,
    spec: DomainSpec,
    scope: ScopeId,
    /// What each column of each table holds.
    kinds: HashMap<(&'static str, String), String>,
}

/// What a statement came to.
struct Outcome {
    answer: Result<(Vec<String>, u64), StoreError>,
    own: Vec<String>,
    others: Vec<String>,
}

/// What each parameter is given.
struct Given<'v>(Vec<(&'static str, Value<'v>)>);

impl Params for Given<'_> {
    fn each(&self, bind: &mut dyn FnMut(&'static str, Value<'_>)) {
        self.0.iter().for_each(|(name, value)| bind(name, *value));
    }
}

/// A home of `domains` alone. What the rows of other domains and a `CHECK` ask
/// of a row is not known here, so neither is asked.
pub(super) fn opens(domains: &[DomainSpec]) -> Result<Engine, String> {
    let terms = Terms {
        // SQLite looks at the time once in many steps, and a statement of a
        // few rows ends before it does.
        budget: Some(Duration::from_millis(200)),
        ..terms(&clock(), None, domains)
    };
    let rules = "PRAGMA foreign_keys = OFF; PRAGMA ignore_check_constraints = ON";
    let opened = open::bench(&terms, rules).map_err(|fault| told(&fault))?;
    Ok(opened.0)
}

impl Bench {
    /// The first of `scopes` is the one it is about.
    fn of(below: &[DomainSpec], spec: DomainSpec, scopes: &[ScopeId]) -> Result<Self, String> {
        let domains: Vec<_> = below.iter().copied().chain([spec]).collect();
        let tables = domains.iter().flat_map(|domain| domain.tables);
        let engine = opens(&domains)?;
        let mut kinds = HashMap::new();
        for table in tables.clone() {
            let columns = schema::columns(&engine.db, table.name).expect("the table is there");
            kinds.extend(
                columns
                    .into_iter()
                    .map(|it| ((table.name, it.name), it.kind)),
            );
        }
        let bench = Self {
            engine,
            spec,
            scope: scopes[0],
            kinds,
        };
        for table in tables {
            match owner(table.scope) {
                None => bench.fill(table, None),
                Some(_) => scopes
                    .iter()
                    .filter(|scope| Reach::by(**scope).covers(Reach::of(table.scope)))
                    .for_each(|scope| bench.fill(table, Some(*scope))),
            }
        }
        Ok(bench)
    }

    /// Two rows of `scope`, the same as every other's but for whose they
    /// are.
    fn fill(&self, table: &Table, scope: Option<ScopeId>) {
        let columns = schema::columns(&self.engine.db, table.name).expect("the table is there");
        let columns: Vec<_> = columns.iter().filter(|column| !column.computed).collect();
        let names: Vec<_> = columns
            .iter()
            .map(|column| sql::name(&column.name))
            .collect();
        for row in 1..=2 {
            let value = |column: &&Column| match (column.kind.as_str(), scope) {
                (_, Some(scope)) if Some(column.name.as_str()) == owner(table.scope) => {
                    sql::text(&scope.to_string())
                }
                ("TEXT", _) => sql::text(&row.to_string()),
                ("BLOB", _) => format!("x'0{row}'"),
                _ => row.to_string(),
            };
            let sql = format!(
                "INSERT OR IGNORE INTO {} ({}) VALUES ({})",
                sql::name(table.name),
                names.join(", "),
                columns.iter().map(value).collect::<Vec<_>>().join(", ")
            );
            self.engine.db.batch(&sql).expect("the row fits its table");
        }
    }

    /// Every row of a tenant's table of which `whose` holds.
    fn rows(&self, whose: &str) -> Vec<String> {
        let mut found = Vec::new();
        for table in self.spec.tables {
            let Some(owner) = owner(table.scope) else {
                continue;
            };
            let sql = format!(
                "SELECT * FROM main.{} WHERE {} {whose} ?",
                sql::name(table.name),
                sql::name(owner)
            );
            let rows = self.engine.db.rows(&sql, [self.scope.to_string()], |row| {
                let columns = row.as_ref().column_count();
                let values = (0..columns).map(|at| Ok(format!("{:?}", row.get_ref(at)?)));
                values.collect::<rusqlite::Result<Vec<_>>>()
            });
            let rows = rows.expect("the table is there");
            found.extend(rows.iter().map(|row| format!("{} {row:?}", table.name)));
        }
        found.sort();
        found
    }

    fn others(&self) -> Vec<String> {
        self.rows("<>")
    }

    /// The kind of the column a parameter is named for: one of the table the
    /// statement changes, or of any. One named for none is a number.
    fn kind(&self, plan: &Plan, param: &str) -> &str {
        let changed = match plan.statement.shape {
            Shape::Insert { table, .. }
            | Shape::Update { table, .. }
            | Shape::Delete { table, .. } => Some(table),
            Shape::Query { .. } | Shape::Search { .. } => None,
        };
        let tables = self.spec.tables.iter().map(|table| table.name);
        let mut found = changed.into_iter().chain(tables);
        let kind = found.find_map(|table| self.kinds.get(&(table, param.to_owned())));
        kind.map_or("INTEGER", String::as_str)
    }

    /// Runs one statement and undoes it.
    fn run(&self, plan: &Plan, place: Place, give: Give) -> Outcome {
        let number = if let Give::Fitting(number) = give {
            number
        } else {
            0
        };
        let (text, bytes) = (number.to_string(), [number]);
        let value = |param: &str| match (give, self.kind(plan, param)) {
            (Give::Same(value), _) => value,
            (Give::Fitting(_), "TEXT") => Value::Text(&text),
            (Give::Fitting(_), "BLOB") => Value::Blob(&bytes),
            (Give::Fitting(_), _) => Value::Integer(i64::from(number)),
        };
        // A caller names what it binds in its own text. These few are kept
        // for as long as the test's process runs.
        let names = plan.params.iter().filter(|name| *name != "seat");
        let params = names.map(|name| (&*name.clone().leak(), value(name)));
        let params = Given(params.collect());
        let mut rows = Vec::new();
        self.engine.db.batch("BEGIN").expect("none is open");
        self.engine.db.limit(self.engine.budget);
        let ran = self.engine.run(plan, place, &params, &mut |row| {
            rows.push(format!("{row:?}"));
            Ok(())
        });
        self.engine.db.limit(None);
        rows.sort();
        let outcome = Outcome {
            answer: ran.map(|changed| (rows, changed.0)),
            own: self.rows("="),
            others: self.others(),
        };
        self.engine.broken.take();
        if self.engine.db.in_transaction() {
            self.engine.db.batch("ROLLBACK").expect("one is open");
        }
        outcome
    }

    /// Deletes the scope a row at a time, and fails unless it is gone and
    /// nothing else is.
    fn purges(&self) -> Result<(), String> {
        let (mut left, others) = (self.rows("=").len(), self.others());
        self.engine.db.batch("BEGIN").expect("none is open");
        while self.engine.purge(self.spec.prefix, self.scope, 1) == Ok(Purged::More) {
            let now = self.rows("=").len();
            if now + 1 != left {
                return Err(format!("a purge of one row left {now} of {left}"));
            }
            left = now;
        }
        self.engine.db.batch("COMMIT").expect("one is open");
        if left != 0 {
            return Err(format!("a purge leaves {:?}", self.rows("=")));
        }
        if self.others() != others {
            return Err("a purge deletes another scope's rows".to_owned());
        }
        for index in self.spec.search {
            let name = sql::name(index.name);
            let sql = format!("INSERT INTO {name} ({name}, rank) VALUES ('integrity-check', 1)");
            let whole = self.engine.db.batch(&sql);
            whole.map_err(|why| format!("{} is not as its table is: {why}", index.name))?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Migration, TableScope};

    const fn query(name: &'static str, sql: &'static str) -> Statement {
        Statement {
            name,
            shape: Shape::Query { sql },
        }
    }

    const SPEC: DomainSpec = DomainSpec {
        prefix: "try_",
        after: &[],
        migrations: &[Migration {
            name: "0001_rows",
            sql: "CREATE TABLE try_rows (scope_id TEXT NOT NULL, seq INTEGER NOT NULL, \
                  PRIMARY KEY (scope_id, seq)) STRICT",
        }],
        tables: &[Table {
            name: "try_rows",
            scope: TableScope::Either,
        }],
        exports: &[],
        blobs: &[],
        row_bytes: &[],
        search: &[],
        statements: &[query("ROWS", "SELECT t.seq FROM own_try_rows t")],
        emits: &[],
        consumers: &[],
    };

    fn with(statements: &'static [Statement]) -> DomainSpec {
        DomainSpec { statements, ..SPEC }
    }

    /// The rules a statement is judged by leave nothing for this to find.
    /// So it is shown a view and a trigger that no home has.
    #[test]
    fn a_view_or_a_change_that_reaches_another_scope_is_found() {
        assert_eq!(compare(&[], SPEC, ""), Ok(()));
        let view = |rows: &str| {
            format!("DROP VIEW own_try_rows; CREATE TEMP VIEW own_try_rows AS SELECT {rows}")
        };
        let all = view("* FROM main.try_rows WHERE scope_id > ''");
        assert_eq!(
            compare(&[], SPEC, &all),
            Err("ROWS shows another scope's rows".to_owned())
        );
        const COUNT: Statement = query("COUNT", "SELECT count(*) AS n FROM own_try_rows");
        let count = with(&[COUNT]);
        assert_eq!(compare(&[], count, ""), Ok(()));
        assert_eq!(
            compare(&[], count, &all),
            Err("COUNT shows another scope's rows".to_owned())
        );
        let drop = with(&[Statement {
            name: "DROP",
            shape: Shape::Delete {
                table: "try_rows",
                condition: "seq = :seq",
            },
        }]);
        assert_eq!(compare(&[], drop, ""), Ok(()));
        let spreads = "CREATE TEMP TRIGGER spreads AFTER DELETE ON main.try_rows \
                       BEGIN DELETE FROM try_rows WHERE seq = old.seq; END";
        assert_eq!(
            compare(&[], drop, spreads),
            Err("DROP changes another scope's rows".to_owned())
        );
    }

    /// A domain whose only statement is `shape`, over these tables too.
    fn lone(sql: &'static str, tables: &'static [Table], shape: Shape) -> DomainSpec {
        let name = "LONE";
        DomainSpec {
            migrations: Box::leak(Box::new([Migration {
                name: "0001_rows",
                sql,
            }])),
            tables,
            statements: Box::leak(Box::new([Statement { name, shape }])),
            ..SPEC
        }
    }

    const fn table(name: &'static str, scope: TableScope) -> Table {
        Table { name, scope }
    }

    #[test]
    fn a_statement_of_the_security_tables_is_run_too() {
        let sql = "CREATE TABLE try_locks (id TEXT NOT NULL PRIMARY KEY, code BLOB NOT NULL, \
                   n INTEGER NOT NULL) STRICT";
        const LOCKS: &[Table] = &[table("try_locks", TableScope::Security)];
        let run = |shape| compare(&[], lone(sql, LOCKS, shape), "");
        let find = |sql| run(Shape::Query { sql });
        assert_eq!(
            find("SELECT l.code FROM try_locks l WHERE l.id = :id"),
            Ok(())
        );
        // Each is prepared well, and fails whenever it is run.
        let never = |found: Result<(), String>| {
            let why = found.unwrap_err();
            assert!(why.starts_with("LONE is never done: "), "{why}");
        };
        never(find("SELECT json_extract('{', '$.a') FROM try_locks"));
        never(find("SELECT 1.5 FROM try_locks"));
        never(find("SELECT l.n FROM try_locks l LIMIT 'some'"));
        // A row of all three kinds, and one that lacks what its table asks.
        let table = "try_locks";
        let insert = |columns| run(Shape::Insert { table, columns });
        assert_eq!(insert(&["id", "code", "n"]), Ok(()));
        never(insert(&["id", "code"]));
    }

    /// The controls of `never`: what is run in one kind of scope alone, and
    /// what cannot be run at all.
    #[test]
    fn a_statement_no_transaction_can_run_is_found() {
        let sql = "CREATE TABLE try_own (athanor_id TEXT NOT NULL PRIMARY KEY, n INTEGER) STRICT; \
                   CREATE TABLE try_ours (shared_thread_id TEXT NOT NULL PRIMARY KEY, n INTEGER) \
                   STRICT; \
                   CREATE TABLE try_locks (n INTEGER NOT NULL PRIMARY KEY) STRICT";
        const ALL: &[Table] = &[
            table("try_own", TableScope::Athanor),
            table("try_ours", TableScope::Shared),
            table("try_locks", TableScope::Security),
        ];
        let find = |query| compare(&[], lone(sql, ALL, Shape::Query { sql: query }), "");
        assert_eq!(find("SELECT n FROM own_try_own"), Ok(()));
        assert_eq!(find("SELECT n FROM own_try_ours WHERE :seat <> ''"), Ok(()));
        for query in [
            "SELECT o.n FROM own_try_own o JOIN own_try_ours s ON s.n = o.n",
            "SELECT o.n FROM own_try_own o JOIN try_locks l ON l.n = o.n",
        ] {
            let why = find(query).unwrap_err();
            assert!(why.starts_with("LONE runs nowhere"), "{query}: {why}");
        }
    }

    #[test]
    fn a_query_without_an_end_is_found() {
        let endless = "WITH RECURSIVE n (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) \
                       SELECT count(*) AS n FROM n, own_try_rows";
        let spec = DomainSpec {
            statements: Box::leak(Box::new([query("ENDLESS", endless)])),
            ..SPEC
        };
        assert_eq!(
            compare(&[], spec, ""),
            Err("ENDLESS does not end".to_owned())
        );
    }
}
